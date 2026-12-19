//! A cache store in place of the memory cache: what every client must do with one, from
//! conformance/cache.json, with stores that work, fail, hang and answer rubbish, and the Redis
//! and SQL adapters against fakes and, where one is named, a real Redis, PostgreSQL or MariaDB.

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use detoxify_sh::cache::{
    DEFAULT_TABLE, InvalidTableName, RedisConnection, RedisStore, SqlDialect, SqlExecutor,
    SqlStatements, SqlStore, SqlValue,
};
use detoxify_sh::{
    AnalyzeResult, CacheFuture, CacheOperation, CacheStore, DEFAULT_CACHE_TIMEOUT, Detoxify,
    MAX_TEXT_LENGTH, PublishableKeyParams, cache_key,
};
use serde_json::Value;

const SCORES: &str = r#"{"model":"original","scores":{"toxicity":0.5,"severe_toxicity":0.1,"obscene":0.1,"threat":0.1,"insult":0.1,"identity_attack":0.1}}"#;
const MINTED: &str =
    r#"{"id":"pk_1","publishable_key":"dtxp_minted","expires_at":"2030-01-01T00:00:00.000Z"}"#;

/// The shared specification and its examples.
fn spec() -> Value {
    let file = concat!(env!("CARGO_MANIFEST_DIR"), "/../conformance/cache.json");

    serde_json::from_str(&std::fs::read_to_string(file).unwrap()).unwrap()
}

fn strings(value: &Value) -> Vec<&str> {
    value
        .as_array()
        .unwrap()
        .iter()
        .map(|value| value.as_str().unwrap())
        .collect()
}

/// A server that answers each request with the next of `responses` (the last repeating) and
/// counts them.
struct Server {
    url: String,
    served: Arc<AtomicUsize>,
}

impl Server {
    fn start(responses: &[(u16, &str)]) -> Self {
        let responses: Vec<(u16, String)> = responses
            .iter()
            .map(|(status, body)| (*status, body.to_string()))
            .collect();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let served = Arc::new(AtomicUsize::new(0));
        let count = served.clone();

        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut stream) = stream else { return };
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut length = 0;
                let mut line = String::new();

                loop {
                    line.clear();
                    reader.read_line(&mut line).unwrap();
                    if line.trim_end().is_empty() {
                        break;
                    }
                    if let Some((name, value)) = line.trim_end().split_once(':') {
                        if name.eq_ignore_ascii_case("content-length") {
                            length = value.trim().parse().unwrap();
                        }
                    }
                }
                reader.read_exact(&mut vec![0; length]).unwrap();
                let (status, body) = &responses[count
                    .fetch_add(1, Ordering::SeqCst)
                    .min(responses.len() - 1)];
                let _ = write!(
                    stream,
                    "HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                    body.len()
                );
            }
        });

        Self { url, served }
    }

    fn count(&self) -> usize {
        self.served.load(Ordering::SeqCst)
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Mood {
    Working,
    Failing,
    Hanging,
}

/// A store in memory that can be told to fail or never to answer.
struct FakeStore {
    mood: Mood,
    kept: Mutex<HashMap<String, (String, u64)>>,
}

impl FakeStore {
    fn new(mood: Mood) -> Arc<Self> {
        Arc::new(Self {
            mood,
            kept: Mutex::new(HashMap::new()),
        })
    }

    fn working() -> Arc<Self> {
        Self::new(Mood::Working)
    }

    fn holding(key: &str, value: &str) -> Arc<Self> {
        let store = Self::working();

        store.put(key, value);
        store
    }

    fn put(&self, key: &str, value: &str) {
        self.kept
            .lock()
            .unwrap()
            .insert(key.to_string(), (value.to_string(), 0));
    }

    fn value(&self, key: &str) -> Option<String> {
        self.kept
            .lock()
            .unwrap()
            .get(key)
            .map(|(value, _)| value.clone())
    }

    fn entries(&self) -> Vec<(String, String, u64)> {
        self.kept
            .lock()
            .unwrap()
            .iter()
            .map(|(key, (value, ttl))| (key.clone(), value.clone(), *ttl))
            .collect()
    }

    async fn mood(&self) -> Result<(), std::io::Error> {
        match self.mood {
            Mood::Working => Ok(()),
            Mood::Failing => Err(std::io::Error::other("the store is down")),
            Mood::Hanging => std::future::pending().await,
        }
    }
}

impl CacheStore for FakeStore {
    fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>> {
        Box::pin(async move {
            self.mood().await?;

            Ok(self.value(key))
        })
    }

    fn set<'a>(&'a self, key: &'a str, value: &'a str, ttl_seconds: u64) -> CacheFuture<'a, ()> {
        Box::pin(async move {
            self.mood().await?;
            self.kept
                .lock()
                .unwrap()
                .insert(key.to_string(), (value.to_string(), ttl_seconds));

            Ok(())
        })
    }
}

type Heard = Arc<Mutex<Vec<(CacheOperation, String)>>>;

fn client(server: &Server) -> detoxify_sh::Builder {
    Detoxify::builder()
        .api_key("dtx_test")
        .base_url(&server.url)
        .sleep(|_| async {})
}

/// A builder whose cache errors land in the list beside it.
fn listening(server: &Server) -> (detoxify_sh::Builder, Heard) {
    let heard = Heard::default();
    let list = heard.clone();
    let builder = client(server).on_cache_error(move |error, operation| {
        list.lock().unwrap().push((operation, error.to_string()));
    });

    (builder, heard)
}

#[test]
fn keys_are_the_shared_ones() {
    let spec = spec();

    for example in spec["keys"].as_array().unwrap() {
        // An example without a model is a request that names none.
        let (base_url, model, text) = (
            example["baseUrl"].as_str().unwrap(),
            example["model"].as_str(),
            example["text"].as_str().unwrap(),
        );

        assert_eq!(cache_key(base_url, model, text), example["key"], "{text}");
        // The address's own slashes at its end are not part of it.
        assert_eq!(
            cache_key(&format!("{base_url}//"), model, text),
            example["key"]
        );
        assert!(
            example["key"]
                .as_str()
                .unwrap()
                .starts_with(spec["keyPrefix"].as_str().unwrap())
        );
    }
}

#[test]
fn no_model_and_the_default_model_named_have_one_key() {
    let address = "https://api.example.test";

    assert_eq!(
        cache_key(address, None, "hello"),
        cache_key(address, Some("original"), "hello")
    );
    assert_ne!(
        cache_key(address, None, "hello"),
        cache_key(address, Some("textdetox"), "hello")
    );
}

const ONE_SCORE: &str = r#"{"model":"textdetox","scores":{"toxicity":0.9}}"#;

#[tokio::test]
async fn each_models_results_have_keys_of_their_own_and_no_model_is_the_default_model() {
    let server = Server::start(&[(200, SCORES), (200, ONE_SCORE)]);
    let store = FakeStore::working();
    let detoxify = client(&server).cache(store.clone()).build().unwrap();
    let textdetox = || detoxify_sh::AnalyzeOptions::new().model("textdetox");

    // Each twice: the second is answered by the store. The default model named is no model
    // named, so it is answered by the store the first time too.
    for _ in 0..2 {
        let plain = detoxify.analyze("hello").await.unwrap();
        let named = detoxify
            .analyze_with(
                "hello",
                detoxify_sh::AnalyzeOptions::new().model("original"),
            )
            .await
            .unwrap();

        assert_eq!(plain.model, "original");
        assert_eq!(named, plain);
        let one = detoxify.analyze_with("hello", textdetox()).await.unwrap();

        assert_eq!((one.scores.toxicity, one.scores.insult), (0.9, None));
    }
    assert_eq!(server.count(), 2);
    let mut entries = store.entries();

    entries.sort();
    // A one-score result is written with the one score, and nothing for the rest.
    let mut expected = [
        (
            cache_key(&server.url, None, "hello"),
            SCORES.to_string(),
            21_600,
        ),
        (
            cache_key(&server.url, Some("textdetox"), "hello"),
            ONE_SCORE.to_string(),
            21_600,
        ),
    ];

    // Both sorted: a key is a hash of the server's address, which differs on every run, so
    // which of the two comes first does too.
    expected.sort();
    assert_eq!(entries, expected);
    // A client whose own model it is finds the same entry.
    let other = client(&server)
        .model("textdetox")
        .cache(store.clone())
        .build()
        .unwrap();

    assert_eq!(other.analyze("hello").await.unwrap().model, "textdetox");
    assert_eq!(server.count(), 2);
}

#[tokio::test]
async fn a_result_is_written_with_the_scores_it_has_in_the_apis_order() {
    // Out of order, with a field no client knows and a score that is not a number.
    let answer = r#"{"scores":{"insult":0.7,"threat":"high","something_new":1,"toxicity":0.9},"model":"a-later-model"}"#;
    let server = Server::start(&[(200, answer)]);
    let store = FakeStore::working();
    let detoxify = client(&server)
        .model("a-later-model")
        .cache(store.clone())
        .build()
        .unwrap();

    detoxify.analyze("hello").await.unwrap();
    assert_eq!(
        store
            .value(&cache_key(&server.url, Some("a-later-model"), "hello"))
            .as_deref(),
        Some(r#"{"model":"a-later-model","scores":{"toxicity":0.9,"insult":0.7}}"#)
    );
}

#[test]
fn the_default_time_limit_is_the_shared_one() {
    assert_eq!(
        DEFAULT_CACHE_TIMEOUT,
        Duration::from_millis(spec()["timeoutMs"].as_u64().unwrap())
    );
}

#[tokio::test]
async fn values_any_client_wrote_are_read() {
    let server = Server::start(&[(200, SCORES)]);

    for example in spec()["values"].as_array().unwrap() {
        let key = cache_key(&server.url, None, "hello");
        let store = FakeStore::holding(&key, example["value"].as_str().unwrap());
        let detoxify = client(&server).cache(store).build().unwrap();
        let expected: AnalyzeResult = serde_json::from_value(example["result"].clone()).unwrap();
        let read = detoxify.analyze("hello").await.unwrap();

        assert_eq!(read, expected);
        // Exactly the scores beside it: one the example lacks is absent, not null or zero.
        let scores = |result: &Value| -> Vec<String> {
            result["scores"]
                .as_object()
                .unwrap()
                .keys()
                .cloned()
                .collect()
        };

        assert_eq!(
            scores(&serde_json::to_value(&read).unwrap()),
            scores(&example["result"])
        );
    }
    assert_eq!(server.count(), 0);
}

#[tokio::test]
async fn a_value_that_is_not_a_result_is_a_miss_and_is_replaced() {
    let spec = spec();
    let invalid = strings(&spec["invalidValues"]);
    let server = Server::start(&[(200, SCORES)]);
    let key = cache_key(&server.url, None, "hello");

    for (index, value) in invalid.iter().enumerate() {
        let store = FakeStore::holding(&key, value);
        let (builder, heard) = listening(&server);
        let detoxify = builder.cache(store.clone()).build().unwrap();
        let result = detoxify.analyze("hello").await.unwrap();

        assert_eq!(result.scores.toxicity, 0.5, "{value}");
        assert_eq!(server.count(), index + 1, "{value}");
        assert_eq!(store.value(&key).as_deref(), Some(SCORES), "{value}");
        // Rubbish is a miss, not a failure of the store.
        assert!(heard.lock().unwrap().is_empty());
    }
}

#[tokio::test]
async fn two_clients_share_a_hit_and_the_store_never_holds_the_text() {
    let server = Server::start(&[(200, SCORES)]);
    let store = FakeStore::working();
    let text = "a secret nobody else should read";
    let first = client(&server).cache(store.clone()).build().unwrap();
    let second = client(&server).cache(store.clone()).build().unwrap();

    assert_eq!(
        first.analyze(text).await.unwrap(),
        second.analyze(text).await.unwrap()
    );
    assert_eq!(server.count(), 1);
    // One entry: the hash for a key, the API's JSON written compactly for a value, kept for
    // the shared lifetime.
    assert_eq!(
        store.entries(),
        [(
            cache_key(&server.url, None, text),
            SCORES.to_string(),
            spec()["ttlSeconds"].as_u64().unwrap()
        )]
    );
    assert!(!format!("{:?}", store.entries()).contains("secret"));
}

#[tokio::test]
async fn a_store_replaces_the_memory_cache() {
    /// Keeps nothing, so every hit could only have come from memory.
    struct Forgetful;

    impl CacheStore for Forgetful {
        fn get<'a>(&'a self, _: &'a str) -> CacheFuture<'a, Option<String>> {
            Box::pin(async { Ok(None) })
        }

        fn set<'a>(&'a self, _: &'a str, _: &'a str, _: u64) -> CacheFuture<'a, ()> {
            Box::pin(async { Ok(()) })
        }
    }
    let server = Server::start(&[(200, SCORES)]);
    // By value, in an `Arc`, and as `Arc<dyn CacheStore>`: all are stores.
    let stores: [detoxify_sh::Cache; 3] = [
        Forgetful.into(),
        Arc::new(Forgetful).into(),
        (Arc::new(Forgetful) as Arc<dyn CacheStore>).into(),
    ];

    for (index, store) in stores.into_iter().enumerate() {
        let detoxify = client(&server).cache(store).build().unwrap();

        detoxify.analyze("hello").await.unwrap();
        detoxify.analyze("hello").await.unwrap();
        assert_eq!(server.count(), (index + 1) * 2);
    }
}

#[tokio::test]
async fn an_error_is_never_kept() {
    let error = r#"{"error":{"code":"invalid_request","message":"No."}}"#;
    let server = Server::start(&[(400, error), (200, SCORES)]);
    let store = FakeStore::working();
    let detoxify = client(&server).cache(store.clone()).build().unwrap();

    assert!(detoxify.analyze("hello").await.is_err());
    assert!(store.entries().is_empty());
    assert!(detoxify.analyze("hello").await.is_ok());
    assert_eq!(server.count(), 2);
    assert_eq!(store.entries().len(), 1);
}

#[tokio::test]
async fn a_store_that_fails_never_fails_a_call() {
    let server = Server::start(&[(200, SCORES)]);
    let (builder, heard) = listening(&server);
    let detoxify = builder
        .cache(FakeStore::new(Mood::Failing))
        .build()
        .unwrap();

    assert_eq!(
        detoxify.analyze("hello").await.unwrap().scores.toxicity,
        0.5
    );
    assert_eq!(server.count(), 1);
    assert_eq!(
        *heard.lock().unwrap(),
        [
            (CacheOperation::Get, "the store is down".to_string()),
            (CacheOperation::Set, "the store is down".to_string()),
        ]
    );
    // Nobody listening is fine too.
    let quiet = client(&server)
        .cache(FakeStore::new(Mood::Failing))
        .build()
        .unwrap();

    assert!(quiet.analyze("hello").await.is_ok());
}

#[tokio::test]
async fn a_store_that_hangs_is_given_up_on() {
    let server = Server::start(&[(200, SCORES)]);
    let (builder, heard) = listening(&server);
    let detoxify = builder
        .cache(FakeStore::new(Mood::Hanging))
        .cache_timeout(Duration::from_millis(30))
        .build()
        .unwrap();
    let started = Instant::now();

    assert!(detoxify.analyze("hello").await.is_ok());
    assert!(started.elapsed() < Duration::from_secs(2));
    assert_eq!(server.count(), 1);
    assert_eq!(
        *heard.lock().unwrap(),
        [
            (
                CacheOperation::Get,
                "The cache store's get took too long.".to_string()
            ),
            (
                CacheOperation::Set,
                "The cache store's set took too long.".to_string()
            ),
        ]
    );
}

#[tokio::test]
async fn a_hook_that_panics_does_not_fail_the_call() {
    let server = Server::start(&[(200, SCORES)]);
    let detoxify = client(&server)
        .cache(FakeStore::new(Mood::Failing))
        .on_cache_error(|_, operation| panic!("the hook itself broke on {operation}"))
        .build()
        .unwrap();

    assert_eq!(
        detoxify.analyze("hello").await.unwrap().scores.toxicity,
        0.5
    );
}

#[tokio::test]
async fn each_segment_of_a_long_text_has_a_key_of_its_own() {
    let server = Server::start(&[(200, SCORES)]);
    let store = FakeStore::working();
    let detoxify = client(&server).cache(store.clone()).build().unwrap();
    let sentence = format!("{}.", "a".repeat(MAX_TEXT_LENGTH - 1));
    let text = format!("{sentence} {sentence}");

    detoxify.analyze(&text).await.unwrap();
    assert_eq!(server.count(), 1, "the second segment is the first's text");
    assert_eq!(
        store.entries()[0].0,
        cache_key(&server.url, None, &sentence),
        "keyed by the segment as it was sent"
    );
}

#[tokio::test]
async fn client_mode_takes_a_store_and_a_minted_key_is_never_kept() {
    let server = Server::start(&[(200, SCORES)]);
    let store = FakeStore::working();
    let app = Detoxify::builder()
        .publishable_key("dtxp_test")
        .base_url(&server.url)
        .cache(store.clone())
        .build()
        .unwrap();

    app.analyze("hello").await.unwrap();
    app.analyze("hello").await.unwrap();
    assert_eq!(server.count(), 1);

    let minting = Server::start(&[(200, MINTED)]);
    let kept = FakeStore::working();
    let detoxify = client(&minting).cache(kept.clone()).build().unwrap();

    for _ in 0..2 {
        detoxify
            .create_publishable_key(PublishableKeyParams::default())
            .await
            .unwrap();
    }
    assert_eq!(minting.count(), 2);
    assert!(kept.entries().is_empty());
}

#[cfg(feature = "blocking")]
#[test]
fn the_blocking_client_uses_a_store_too() {
    let server = Server::start(&[(200, SCORES)]);
    let store = FakeStore::working();
    let build = |store: Arc<FakeStore>| {
        detoxify_sh::blocking::Detoxify::builder()
            .api_key("dtx_test")
            .base_url(&server.url)
            .cache(store)
            .cache_timeout(Duration::from_millis(30))
            .build()
            .unwrap()
    };
    let (first, second) = (build(store.clone()), build(store.clone()));

    assert_eq!(
        first.analyze("hello").unwrap(),
        second.analyze("hello").unwrap()
    );
    assert_eq!(server.count(), 1);
    assert_eq!(store.entries()[0].0, cache_key(&server.url, None, "hello"));

    // Used from several threads at once, each driving its own call.
    std::thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(|| assert!(first.analyze("hello").is_ok()));
        }
    });
    assert_eq!(server.count(), 1);

    let started = Instant::now();

    assert!(
        build(FakeStore::new(Mood::Hanging))
            .analyze("hello")
            .is_ok()
    );
    assert!(
        build(FakeStore::new(Mood::Failing))
            .analyze("hello")
            .is_ok()
    );
    assert!(started.elapsed() < Duration::from_secs(2));
    assert_eq!(server.count(), 3);
}

// The SQL adapter.

const DIALECTS: [(&str, SqlDialect); 3] = [
    ("postgres", SqlDialect::Postgres),
    ("mysql", SqlDialect::MySql),
    ("sqlite", SqlDialect::Sqlite),
];

/// A statement from cache.json as a driver is sent it: the table named, and for PostgreSQL
/// each `?` numbered.
fn expected(statement: &Value, name: &str, table: &str) -> String {
    let sql = statement.as_str().unwrap().replace("{table}", table);

    if name != "postgres" {
        return sql;
    }
    let mut parts = sql.split('?');
    let mut numbered = parts.next().unwrap().to_string();

    for (index, part) in parts.enumerate() {
        numbered += &format!("${}{part}", index + 1);
    }

    numbered
}

#[test]
fn the_statements_are_the_shared_ones() {
    let spec = spec();
    let sql = &spec["sql"];

    assert_eq!(DEFAULT_TABLE, sql["table"]);
    assert_eq!(
        strings(&sql["dialects"]),
        DIALECTS.map(|(name, _)| name),
        "a dialect for each the specification names"
    );
    for (name, dialect) in DIALECTS {
        for table in [DEFAULT_TABLE, "Results_2"] {
            let statements = SqlStatements::new(dialect, table).unwrap();

            assert_eq!(
                statements.create_table,
                expected(&sql["createTable"], name, table)
            );
            assert_eq!(statements.get, expected(&sql["get"], name, table));
            assert_eq!(statements.set, expected(&sql["set"][name], name, table));
            assert_eq!(statements.purge, expected(&sql["purge"], name, table));
        }
    }
    assert!(
        SqlStatements::new(SqlDialect::Postgres, DEFAULT_TABLE)
            .unwrap()
            .set
            .contains("VALUES ($1, $2, $3)")
    );
}

#[test]
fn a_table_name_that_is_not_a_plain_name_is_refused() {
    for table in [
        "",
        "1table",
        "my table",
        "my-table",
        "public.cache",
        "cache;",
        "cache\"",
        "cache`",
        "cache--",
        "t(x)",
        "caché",
        "x; DROP TABLE users",
    ] {
        for (_, dialect) in DIALECTS {
            assert_eq!(
                SqlStatements::new(dialect, table),
                Err(InvalidTableName),
                "{table}"
            );
            assert!(
                SqlStore::new(Recorder::default(), dialect)
                    .table(table)
                    .is_err()
            );
        }
    }
    assert!(SqlStatements::new(SqlDialect::Sqlite, "_cache_9").is_ok());
}

/// One statement as an executor was sent it.
type Sent = (String, Vec<String>);

/// A database that records what it is sent and answers every statement with one value.
#[derive(Clone, Default)]
struct Recorder {
    sent: Arc<Mutex<Vec<Sent>>>,
    answer: Option<String>,
}

impl SqlExecutor for Recorder {
    fn run<'a>(
        &'a self,
        sql: &'a str,
        values: &'a [SqlValue<'a>],
    ) -> CacheFuture<'a, Option<String>> {
        Box::pin(async move {
            let values = values
                .iter()
                .map(|value| match value {
                    SqlValue::Text(text) => format!("'{text}'"),
                    SqlValue::Int(number) => number.to_string(),
                })
                .collect();

            self.sent.lock().unwrap().push((sql.to_string(), values));

            Ok(self.answer.clone())
        })
    }
}

#[tokio::test]
async fn the_sql_store_binds_what_the_specification_says() {
    for (name, dialect) in DIALECTS {
        let recorder = Recorder {
            answer: Some("kept".to_string()),
            ..Recorder::default()
        };
        let store = SqlStore::new(recorder.clone(), dialect).clock(|| 1000);
        let statements = store.statements().clone();

        assert_eq!(
            statements,
            SqlStatements::new(dialect, DEFAULT_TABLE).unwrap()
        );
        assert_eq!(store.get("k").await.unwrap().as_deref(), Some("kept"));
        store.set("k", "v", 60).await.unwrap();
        store.purge_expired().await.unwrap();
        store.create_table().await.unwrap();
        // Its own lifetime replaces the client's, and its own table the default.
        let other = store.clone().ttl_seconds(5).table("other").unwrap();

        other.set("k", "v", 60).await.unwrap();
        let text = |values: &[&str]| values.iter().map(|value| value.to_string()).collect();

        assert_eq!(
            *recorder.sent.lock().unwrap(),
            [
                (statements.get, text(&["'k'", "1000"])),
                (statements.set, text(&["'k'", "'v'", "1060"])),
                (statements.purge, text(&["1000"])),
                (statements.create_table, text(&[])),
                (
                    SqlStatements::new(dialect, "other").unwrap().set,
                    text(&["'k'", "'v'", "1005"])
                ),
            ],
            "{name}"
        );
    }
}

#[tokio::test]
async fn a_client_keeps_results_through_the_sql_store() {
    let server = Server::start(&[(200, SCORES)]);
    let recorder = Recorder::default();
    let store = SqlStore::new(recorder.clone(), SqlDialect::MySql).clock(|| 50);
    let detoxify = client(&server).cache(store).build().unwrap();

    detoxify.analyze("hello").await.unwrap();
    let sent = recorder.sent.lock().unwrap();
    let key = format!("'{}'", cache_key(&server.url, None, "hello"));

    assert_eq!(sent[0].1, [key.clone(), "50".to_string()]);
    assert_eq!(
        sent[1].1,
        [key, format!("'{SCORES}'"), (50 + 21600).to_string()]
    );
}

// The Redis adapter.

/// A Redis that records its commands.
#[derive(Clone, Default)]
struct FakeRedis {
    commands: Arc<Mutex<Vec<String>>>,
}

impl RedisConnection for FakeRedis {
    fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>> {
        Box::pin(async move {
            self.commands.lock().unwrap().push(format!("GET {key}"));

            Ok((key == "kept").then(|| "value".to_string()))
        })
    }

    fn set_ex<'a>(&'a self, key: &'a str, value: &'a str, seconds: u64) -> CacheFuture<'a, ()> {
        Box::pin(async move {
            self.commands
                .lock()
                .unwrap()
                .push(format!("SET {key} {value} EX {seconds}"));

            Ok(())
        })
    }
}

#[tokio::test]
async fn the_redis_store_gets_and_sets_with_a_lifetime() {
    let redis = FakeRedis::default();
    let store = RedisStore::new(redis.clone());

    assert_eq!(store.get("kept").await.unwrap().as_deref(), Some("value"));
    assert_eq!(store.get("other").await.unwrap(), None);
    store.set("k", "v", 60).await.unwrap();
    // Its own lifetime replaces the client's; Redis takes no lifetime of 0.
    store
        .clone()
        .ttl_seconds(5)
        .set("k", "v", 60)
        .await
        .unwrap();
    store
        .clone()
        .ttl_seconds(0)
        .set("k", "v", 60)
        .await
        .unwrap();
    assert_eq!(
        *redis.commands.lock().unwrap(),
        [
            "GET kept",
            "GET other",
            "SET k v EX 60",
            "SET k v EX 5",
            "SET k v EX 1"
        ]
    );

    let server = Server::start(&[(200, SCORES)]);
    let detoxify = client(&server).cache(store).build().unwrap();

    detoxify.analyze("hello").await.unwrap();
    assert_eq!(
        redis.commands.lock().unwrap().last().unwrap(),
        &format!(
            "SET {} {SCORES} EX 21600",
            cache_key(&server.url, None, "hello")
        )
    );
}

// Real stores. Each test but SQLite's is skipped unless its variable names one.

/// A text no other run has sent, so its key is this test's own.
#[cfg(any(feature = "redis-1", feature = "sqlx-0_8"))]
fn random_text() -> String {
    use std::hash::{BuildHasher, Hasher};

    let random = std::collections::hash_map::RandomState::new()
        .build_hasher()
        .finish();

    format!("a text of this run {random:x}")
}

/// What a variable names, or nothing, with a line that says the test was skipped.
#[cfg(any(feature = "redis-1", feature = "sqlx-0_8"))]
fn named(variable: &str) -> Option<String> {
    let value = std::env::var(variable).ok().filter(|url| !url.is_empty());

    if value.is_none() {
        eprintln!("store: skipped, {variable} is not set");
    }

    value
}

#[cfg(feature = "redis-1")]
#[tokio::test]
async fn a_real_redis_keeps_results() {
    let Some(url) = named("DETOXIFY_TEST_REDIS_URL") else {
        return;
    };
    let redis = redis::Client::open(url).unwrap();
    let mut plain = redis.get_multiplexed_async_connection().await.unwrap();
    let manager = redis::aio::ConnectionManager::new(redis).await.unwrap();
    let server = Server::start(&[(200, SCORES)]);
    let text = random_text();
    let key = cache_key(&server.url, None, &text);
    // Either kind of connection, and a second client that finds what the first kept.
    let (builder, heard) = listening(&server);
    let first = builder
        .cache(RedisStore::new(plain.clone()).ttl_seconds(90))
        .build()
        .unwrap();
    let (builder, heard_too) = listening(&server);
    let second = builder.cache(RedisStore::new(manager)).build().unwrap();

    assert_eq!(
        first.analyze(&text).await.unwrap(),
        second.analyze(&text).await.unwrap()
    );
    assert_eq!(server.count(), 1);
    assert!(heard.lock().unwrap().is_empty() && heard_too.lock().unwrap().is_empty());

    let kept: Option<String> = redis::cmd("GET")
        .arg(&key)
        .query_async(&mut plain)
        .await
        .unwrap();
    let ttl: i64 = redis::cmd("TTL")
        .arg(&key)
        .query_async(&mut plain)
        .await
        .unwrap();

    assert_eq!(kept.as_deref(), Some(SCORES));
    assert!((1..=90).contains(&ttl), "{ttl}");

    // A value that is not a result is replaced, with the client's own lifetime this time.
    let _: () = redis::cmd("SET")
        .arg(&key)
        .arg("not json")
        .query_async(&mut plain)
        .await
        .unwrap();
    second.analyze(&text).await.unwrap();
    assert_eq!(server.count(), 2);
    let ttl: i64 = redis::cmd("TTL")
        .arg(&key)
        .query_async(&mut plain)
        .await
        .unwrap();

    assert!((21_000..=21_600).contains(&ttl), "{ttl}");
    let _: () = redis::cmd("DEL")
        .arg(&key)
        .query_async(&mut plain)
        .await
        .unwrap();
}

/// What every database must do, in a table of this run's own, dropped afterwards.
#[cfg(feature = "sqlx-0_8")]
async fn check_database<DB>(pool: sqlx::Pool<DB>, dialect: SqlDialect)
where
    DB: sqlx::Database,
    sqlx::Pool<DB>: SqlExecutor,
{
    use std::sync::atomic::AtomicI64;

    let table = format!("detoxify_cache_test_{:x}", std::process::id())
        + &random_text().rsplit(' ').next().unwrap()[..8];
    let now = Arc::new(AtomicI64::new(1_000_000));
    let clock = now.clone();
    let store = SqlStore::new(pool.clone(), dialect)
        .table(&table)
        .unwrap()
        .clock(move || clock.load(Ordering::SeqCst));
    let counting = format!("SELECT CAST(COUNT(*) AS CHAR(20)) FROM {table}");
    let counted = pool.clone();

    // Asked twice, it is still one table.
    store.create_table().await.unwrap();
    store.create_table().await.unwrap();

    let outcome = async move {
        let count = || async {
            let rows = counted.run(&counting, &[]).await.unwrap();

            rows.unwrap().trim().parse::<u32>().unwrap()
        };
        let server = Server::start(&[(200, SCORES)]);
        let text = random_text();
        let key = cache_key(&server.url, None, &text);
        let (builder, heard) = listening(&server);
        let first = builder.cache(store.clone()).build().unwrap();
        let second = client(&server).cache(store.clone()).build().unwrap();

        assert_eq!(
            first.analyze(&text).await.unwrap(),
            second.analyze(&text).await.unwrap()
        );
        assert_eq!(server.count(), 1);
        assert_eq!(*heard.lock().unwrap(), []);
        assert_eq!(store.get(&key).await.unwrap().as_deref(), Some(SCORES));
        assert_eq!(store.get("no such key").await.unwrap(), None);

        // Kept again, a key is still one row, with the new value and time.
        store.set(&key, "again", 10).await.unwrap();
        assert_eq!(store.get(&key).await.unwrap().as_deref(), Some("again"));
        assert_eq!(count().await, 1);

        // Past its time a row is never read, whether or not it has been purged.
        now.fetch_add(10, Ordering::SeqCst);
        assert_eq!(store.get(&key).await.unwrap(), None);
        store.set("another", "value", 10).await.unwrap();
        assert_eq!(count().await, 2);
        store.purge_expired().await.unwrap();
        assert_eq!(count().await, 1);
        assert_eq!(
            store.get("another").await.unwrap().as_deref(),
            Some("value")
        );

        // Rubbish in the table is a miss, and the client writes over it.
        store.set(&key, "{}", 10).await.unwrap();
        first.analyze(&text).await.unwrap();
        assert_eq!(server.count(), 2);
        assert_eq!(store.get(&key).await.unwrap().as_deref(), Some(SCORES));
    };
    // The table goes whether or not the checks passed.
    let outcome = tokio::spawn(outcome).await;

    pool.run(&format!("DROP TABLE {table}"), &[]).await.unwrap();
    outcome.unwrap();
}

#[cfg(feature = "sqlx-0_8")]
#[tokio::test]
async fn sqlite_keeps_results() {
    // One connection, or each would have a memory database of its own.
    let pool = sqlx::sqlite::SqlitePoolOptions::new()
        .max_connections(1)
        .connect("sqlite::memory:")
        .await
        .unwrap();

    check_database(pool, SqlDialect::Sqlite).await;
}

#[cfg(feature = "sqlx-0_8")]
#[tokio::test]
async fn a_real_postgres_keeps_results() {
    let Some(url) = named("DETOXIFY_TEST_POSTGRES_URL") else {
        return;
    };

    check_database(
        sqlx::PgPool::connect(&url).await.unwrap(),
        SqlDialect::Postgres,
    )
    .await;
}

#[cfg(feature = "sqlx-0_8")]
#[tokio::test]
async fn a_real_mysql_or_mariadb_keeps_results() {
    let Some(url) = named("DETOXIFY_TEST_MYSQL_URL") else {
        return;
    };

    check_database(
        sqlx::MySqlPool::connect(&url).await.unwrap(),
        SqlDialect::MySql,
    )
    .await;
}

#[tokio::test]
async fn submit_neither_reads_nor_writes_the_store() {
    let accepted = r#"{"id":"abc","status":"pending","environment":"production"}"#;
    let server = Server::start(&[(202, accepted)]);
    // A store that already holds this text's result: submit must not answer from it.
    let key = cache_key(&server.url, None, "hello");
    let kept = FakeStore::holding(&key, SCORES);
    let detoxify = client(&server).cache(kept.clone()).build().unwrap();

    assert_eq!(
        detoxify.submit("hello", "production").await.unwrap().id,
        "abc"
    );
    detoxify.submit("another", "production").await.unwrap();
    detoxify
        .submit_large("a third", "production")
        .await
        .unwrap();
    assert_eq!(server.count(), 3);
    // And nothing was written: the store holds what it held.
    assert_eq!(kept.entries(), [(key, SCORES.to_string(), 0)]);
}

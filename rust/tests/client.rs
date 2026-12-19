//! The client's own behaviour beyond the conformance cases: chiefly the result cache, which
//! conformance does not cover, and how a long text's segments meet it. Each test talks to a small scripted server on a real socket.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use detoxify_sh::{
    AnalyzeOptions, AnalyzeResult, AsyncResult, BuildError, CacheOptions, Detoxify, DeviceKey,
    Error, MAX_TEXT_LENGTH, Mode, PublishableKeyParams, ResultError, Scores, Submission,
};

const SCORES: &str = r#"{"model":"original","scores":{"toxicity":0.5,"severe_toxicity":0.1,"obscene":0.1,"threat":0.1,"insult":0.1,"identity_attack":0.1}}"#;

/// One recorded request: its headers, names lowercased, and its body. Its first line (the
/// method and the path) is kept among them under `request-line`.
type Recorded = (Vec<(String, String)>, String);

/// A server that answers each request with the next of `responses` (the last repeating), and
/// records the requests: their headers, lowercased, and bodies.
struct Server {
    url: String,
    requests: Arc<Mutex<Vec<Recorded>>>,
}

impl Server {
    fn start(responses: &[(u16, &str)]) -> Self {
        let responses: Vec<(u16, String)> = responses
            .iter()
            .map(|(status, body)| (*status, body.to_string()))
            .collect();

        Self::answering(move |served, _| responses[served.min(responses.len() - 1)].clone())
    }

    /// A server that answers each request with what `answer` makes of how many came before it
    /// and its Authorization header.
    fn answering(answer: impl Fn(usize, Option<&str>) -> (u16, String) + Send + 'static) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let recorded = requests.clone();
        let served = AtomicUsize::new(0);

        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut stream) = stream else { return };
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut headers = Vec::new();
                let mut line = String::new();

                reader.read_line(&mut line).unwrap();
                headers.push(("request-line".to_string(), line.trim_end().to_string()));
                loop {
                    line.clear();
                    reader.read_line(&mut line).unwrap();
                    let Some((name, value)) = line.trim_end().split_once(':') else {
                        break;
                    };

                    headers.push((name.to_ascii_lowercase(), value.trim().to_string()));
                }
                let length = headers
                    .iter()
                    .find(|(name, _)| name == "content-length")
                    .map_or(0, |(_, value)| value.parse().unwrap());
                let mut sent = vec![0; length];

                reader.read_exact(&mut sent).unwrap();
                let (status, body) = answer(
                    served.fetch_add(1, Ordering::SeqCst),
                    headers
                        .iter()
                        .find(|(name, _)| name == "authorization")
                        .map(|(_, value)| value.as_str()),
                );

                recorded
                    .lock()
                    .unwrap()
                    .push((headers, String::from_utf8(sent).unwrap()));

                let _ = write!(
                    stream,
                    "HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                    body.len()
                );
            }
        });

        Self { url, requests }
    }

    fn count(&self) -> usize {
        self.requests.lock().unwrap().len()
    }

    /// Each request's body, in the order they arrived.
    fn bodies(&self) -> Vec<serde_json::Value> {
        self.requests
            .lock()
            .unwrap()
            .iter()
            .map(|(_, body)| serde_json::from_str(body).unwrap())
            .collect()
    }

    /// The text of each request, in the order they arrived.
    fn texts(&self) -> Vec<String> {
        self.requests
            .lock()
            .unwrap()
            .iter()
            .map(|(_, body)| {
                let body: serde_json::Value = serde_json::from_str(body).unwrap();

                body["text"].as_str().unwrap().to_string()
            })
            .collect()
    }

    fn authorization(&self, request: usize) -> Option<String> {
        self.header(request, "authorization")
    }

    fn header(&self, request: usize, name: &str) -> Option<String> {
        self.requests.lock().unwrap()[request]
            .0
            .iter()
            .find(|(header, _)| header == name)
            .map(|(_, value)| value.clone())
    }
}

fn client(server: &Server) -> detoxify_sh::Builder {
    Detoxify::builder()
        .api_key("dtx_test")
        .base_url(&server.url)
        .sleep(|_| async {})
}

#[tokio::test]
async fn analyzing_the_same_text_again_is_answered_from_the_cache() {
    let server = Server::start(&[(200, SCORES)]);
    let detoxify = client(&server).build().unwrap();
    let first = detoxify.analyze("hello").await.unwrap();
    let second = detoxify.analyze("hello").await.unwrap();

    assert_eq!(first, second);
    assert_eq!(first.scores.toxicity, 0.5);
    assert_eq!(server.count(), 1);
    detoxify.analyze("another text").await.unwrap();
    assert_eq!(server.count(), 2);
}

#[tokio::test]
async fn clones_share_one_cache() {
    let server = Server::start(&[(200, SCORES)]);
    let detoxify = client(&server).build().unwrap();
    let clone = detoxify.clone();

    detoxify.analyze("hello").await.unwrap();
    clone.analyze("hello").await.unwrap();
    assert_eq!(server.count(), 1);
}

#[tokio::test]
async fn errors_are_never_cached() {
    let server = Server::start(&[
        (
            400,
            r#"{"error":{"code":"invalid_request","message":"No."}}"#,
        ),
        (200, SCORES),
    ]);
    let detoxify = client(&server).build().unwrap();
    let error = detoxify.analyze("hello").await.unwrap_err();

    assert!(matches!(error, Error::InvalidRequest(_)));
    assert_eq!(error.code(), Some("invalid_request"));
    detoxify.analyze("hello").await.unwrap();
    assert_eq!(server.count(), 2);
}

#[tokio::test]
async fn a_disabled_cache_calls_every_time() {
    let server = Server::start(&[(200, SCORES)]);
    let detoxify = client(&server)
        .cache(CacheOptions::disabled())
        .build()
        .unwrap();

    detoxify.analyze("hello").await.unwrap();
    detoxify.analyze("hello").await.unwrap();
    assert_eq!(server.count(), 2);
}

#[tokio::test]
async fn results_expire_six_hours_after_they_were_fetched() {
    let server = Server::start(&[(200, SCORES)]);
    let start = Instant::now();
    let elapsed = Arc::new(Mutex::new(Duration::ZERO));
    let clock = elapsed.clone();
    let detoxify = client(&server)
        .clock(move || start + *clock.lock().unwrap())
        .build()
        .unwrap();
    let hour = Duration::from_secs(3600);

    detoxify.analyze("hello").await.unwrap();
    *elapsed.lock().unwrap() = hour * 6 - Duration::from_secs(1);
    detoxify.analyze("hello").await.unwrap();
    assert_eq!(server.count(), 1);
    *elapsed.lock().unwrap() = hour * 6;
    detoxify.analyze("hello").await.unwrap();
    assert_eq!(server.count(), 2);
}

#[tokio::test]
async fn the_cache_keeps_the_most_recently_used() {
    let server = Server::start(&[(200, SCORES)]);
    let detoxify = client(&server)
        .cache(CacheOptions {
            max_size: 2,
            max_age: None,
        })
        .build()
        .unwrap();

    for text in ["a", "b", "a", "c", "a", "b"] {
        detoxify.analyze(text).await.unwrap();
    }
    // a, b, (a cached), c evicts b, (a cached), b again evicts c.
    assert_eq!(server.count(), 4);
}

#[tokio::test]
async fn no_api_key_overrides_the_environment() {
    let server = Server::start(&[(200, SCORES)]);

    // SAFETY: the only test in this binary that reads or writes the environment (every other
    // one gives its key), so nothing reads it while it changes.
    unsafe { std::env::set_var("DETOXIFY_API_KEY", "dtx_from_environment") };
    let from_environment = Detoxify::builder().base_url(&server.url).build().unwrap();
    let without = Detoxify::builder()
        .no_api_key()
        .base_url(&server.url)
        .build()
        .unwrap();
    unsafe { std::env::remove_var("DETOXIFY_API_KEY") };

    from_environment.analyze("one").await.unwrap();
    without.analyze("two").await.unwrap();
    assert_eq!(
        server.authorization(0).as_deref(),
        Some("Bearer dtx_from_environment")
    );
    assert_eq!(server.authorization(1), None);
}

const ONE_SCORE: &str = r#"{"model":"textdetox","scores":{"toxicity":0.9}}"#;

fn with_model(model: &str) -> AnalyzeOptions {
    AnalyzeOptions::new().model(model)
}

#[tokio::test]
async fn each_models_answer_for_a_text_is_kept_apart_and_no_model_is_the_default_model() {
    let server = Server::start(&[(200, SCORES), (200, ONE_SCORE), (200, SCORES)]);
    let detoxify = client(&server).build().unwrap();

    for _ in 0..2 {
        let plain = detoxify.analyze("hi").await.unwrap();
        let one = detoxify
            .analyze_with("hi", with_model("textdetox"))
            .await
            .unwrap();
        let named = detoxify
            .analyze_with("hi", with_model("original"))
            .await
            .unwrap();

        assert_eq!(plain.model, "original");
        assert_eq!(one.model, "textdetox");
        assert_eq!(one.scores.toxicity, 0.9);
        // A score the model does not return is absent, not zero.
        assert_eq!(one.scores.insult, None);
        assert_eq!(one.scores.identity_attack, None);
        // The default model named is no model named: one entry, so never sent.
        assert_eq!(named, plain);
    }
    // A text that looks like a model and a text is still only a text.
    detoxify.analyze("9:textdetoxhi").await.unwrap();

    assert_eq!(
        server.bodies(),
        [
            serde_json::json!({ "text": "hi" }),
            serde_json::json!({ "text": "hi", "model": "textdetox" }),
            serde_json::json!({ "text": "9:textdetoxhi" }),
        ]
    );
}

#[tokio::test]
async fn a_client_takes_a_model_for_every_call_which_a_call_may_replace() {
    let server = Server::start(&[(200, ONE_SCORE)]);
    let detoxify = client(&server)
        .model("textdetox")
        .cache(CacheOptions::disabled())
        .build()
        .unwrap();

    detoxify.analyze("hi").await.unwrap();
    detoxify
        .analyze_with("hi", with_model("another"))
        .await
        .unwrap();
    detoxify
        .analyze_segments_with("hi", with_model("a-third"))
        .await
        .unwrap();
    // Options that name none leave it to the client.
    detoxify
        .analyze_with("hi", AnalyzeOptions::new())
        .await
        .unwrap();

    let models: Vec<_> = server
        .bodies()
        .iter()
        .map(|body| body["model"].clone())
        .collect();

    assert_eq!(models, ["textdetox", "another", "a-third", "textdetox"]);
    assert!(format!("{detoxify:?}").contains(r#"model: Some("textdetox")"#));
}

#[tokio::test]
async fn a_model_that_is_not_a_name_is_refused_and_nothing_is_sent() {
    let server = Server::start(&[(200, SCORES)]);
    let built = refusal(client(&server).model("").build());
    let called = client(&server)
        .build()
        .unwrap()
        .analyze_with("hi", with_model(""))
        .await
        .unwrap_err();

    for error in [built, called] {
        assert_eq!(error.code(), Some("invalid_configuration"));
    }
    assert_eq!(server.count(), 0);
}

#[tokio::test]
async fn a_text_is_split_at_its_models_limit_and_analyze_returns_the_highest_toxicity() {
    let server = Server::start(&[
        (200, r#"{"model":"textdetox","scores":{"toxicity":0.2}}"#),
        (200, ONE_SCORE),
    ]);
    let detoxify = client(&server).model("textdetox").build().unwrap();
    // 2,000 characters: more than this model takes, far fewer than the default one does.
    let text = "Aaaa bbbb cccc. ".repeat(125);
    let worst = detoxify.analyze(&text).await.unwrap();
    let sent = server.texts();

    assert_eq!(sent.len(), 2);
    assert_eq!(sent.concat(), text);
    assert!(sent.iter().all(|segment| segment.len() <= 1_500));
    assert_eq!(
        serde_json::to_value(&worst).unwrap(),
        serde_json::json!({ "model": "textdetox", "scores": { "toxicity": 0.9 } })
    );
    // A model this client has never heard of is sent the text whole.
    detoxify
        .analyze_with(&text, with_model("a-later-model"))
        .await
        .unwrap();
    assert_eq!(server.count(), 3);
}

#[cfg(feature = "blocking")]
#[test]
fn the_blocking_client_names_models_and_keeps_them_apart_too() {
    let server = Server::start(&[(200, ONE_SCORE), (200, SCORES)]);
    let detoxify = detoxify_sh::blocking::Detoxify::builder()
        .api_key("dtx_test")
        .base_url(&server.url)
        .model("textdetox")
        .build()
        .unwrap();

    for _ in 0..2 {
        assert_eq!(detoxify.analyze("hi").unwrap().scores.insult, None);
        assert_eq!(
            detoxify
                .analyze_segments_with("hi", with_model("original"))
                .unwrap()[0]
                .scores
                .insult,
            Some(0.1)
        );
    }
    assert_eq!(
        server.bodies(),
        [
            serde_json::json!({ "text": "hi", "model": "textdetox" }),
            serde_json::json!({ "text": "hi", "model": "original" }),
        ]
    );
}

#[tokio::test]
async fn a_seventh_score_from_a_model_that_has_one_is_the_highest_among_segments() {
    let seven = |sexual_explicit: f64| {
        format!(
            r#"{{"model":"unbiased","scores":{{"toxicity":0.1,"severe_toxicity":0.1,"obscene":0.1,"threat":0.1,"insult":0.1,"identity_attack":0.1,"sexual_explicit":{sexual_explicit}}}}}"#
        )
    };
    let (first, second) = (seven(0.2), seven(0.7));
    let server = Server::start(&[(200, &first), (200, &second)]);
    let detoxify = client(&server).model("unbiased").build().unwrap();
    // 3,000 characters: more than this model takes at once, so it is sent as two segments.
    let text = "Aaaa bbbb cccc. ".repeat(125) + &"Dddd eeee ffff. ".repeat(63);
    let worst = detoxify.analyze(&text).await.unwrap();

    assert_eq!(server.count(), 2);
    assert_eq!(worst.scores.sexual_explicit, Some(0.7));
    // The seventh is written last, where every client writes it.
    assert_eq!(serde_json::to_string(&worst).unwrap(), second);
}

fn scores(toxicity: f64, insult: f64) -> Scores {
    Scores {
        toxicity,
        severe_toxicity: Some(0.1),
        obscene: Some(0.1),
        threat: Some(0.1),
        insult: Some(insult),
        identity_attack: Some(0.1),
        sexual_explicit: None,
    }
}

fn result(toxicity: f64, insult: f64) -> AnalyzeResult {
    AnalyzeResult {
        model: "original".to_string(),
        scores: scores(toxicity, insult),
    }
}

/// A server answering the first request with one set of scores and the rest with another.
fn two_answers() -> Server {
    let first = serde_json::to_string(&result(0.9, 0.2)).unwrap();
    let second = serde_json::to_string(&result(0.3, 0.7)).unwrap();

    Server::start(&[(200, &first), (200, &second)])
}

/// 18,600 characters: two segments, the first ending after its last whole sentence.
fn long_text() -> String {
    format!(
        "{}{}",
        "First part. ".repeat(900),
        "Second part. ".repeat(600)
    )
}

#[tokio::test]
async fn a_long_text_is_sent_in_segments_and_analyze_returns_each_scores_highest() {
    let server = two_answers();
    let detoxify = client(&server).build().unwrap();
    let long = long_text();
    let worst = detoxify.analyze(&long).await.unwrap();
    let sent = server.texts();

    assert_eq!(sent.len(), 2);
    assert_eq!(sent.concat(), long);
    assert!(
        sent.iter()
            .all(|segment| segment.encode_utf16().count() <= MAX_TEXT_LENGTH)
    );
    assert!(sent[0].ends_with("Second part."));
    assert_eq!(worst, result(0.9, 0.7));
}

#[tokio::test]
async fn analyze_segments_gives_one_result_per_segment_and_a_list_of_one_for_a_short_text() {
    let server = two_answers();
    let detoxify = client(&server).build().unwrap();

    assert_eq!(
        detoxify.analyze_segments(&long_text()).await.unwrap(),
        [result(0.9, 0.2), result(0.3, 0.7)]
    );
    assert_eq!(detoxify.analyze_segments("short").await.unwrap().len(), 1);
}

#[tokio::test]
async fn each_segment_is_cached_so_a_repeat_sends_nothing_and_the_cache_keeps_its_own_copies() {
    let server = two_answers();
    let detoxify = client(&server).build().unwrap();
    let long = long_text();
    let mut first = detoxify.analyze(&long).await.unwrap();

    // The highest scores were written into the caller's copy, never the cache's.
    first.scores.toxicity = 0.0;
    assert_eq!(
        detoxify.analyze(&long).await.unwrap().scores,
        scores(0.9, 0.7)
    );
    assert_eq!(
        detoxify.analyze_segments(&long).await.unwrap()[0].scores,
        scores(0.9, 0.2)
    );
    assert_eq!(server.count(), 2);
    // A segment on its own is the same cache entry.
    let segment = server.texts().remove(1);

    assert_eq!(detoxify.analyze(&segment).await.unwrap(), result(0.3, 0.7));
    assert_eq!(server.count(), 2);
}

#[tokio::test]
async fn a_long_text_stops_at_the_first_segment_that_fails() {
    let ok = serde_json::to_string(&result(0.9, 0.2)).unwrap();
    let server = Server::start(&[
        (200, &ok),
        (
            400,
            r#"{"error":{"code":"invalid_request","message":"No."}}"#,
        ),
    ]);
    let detoxify = client(&server).build().unwrap();
    let long = format!("{}{}", long_text(), "Third part. ".repeat(1_200));
    let error = detoxify.analyze_segments(&long).await.unwrap_err();

    assert!(matches!(error, Error::InvalidRequest(_)));
    assert_eq!(server.count(), 2);
}

#[tokio::test]
async fn a_long_text_is_sent_whole_with_split_long_texts_off() {
    let server = two_answers();
    let detoxify = client(&server).split_long_texts(false).build().unwrap();
    let long = long_text();

    assert_eq!(detoxify.analyze_segments(&long).await.unwrap().len(), 1);
    assert_eq!(server.texts(), [long]);
}

#[cfg(feature = "blocking")]
#[test]
fn the_blocking_client_splits_long_texts_too() {
    let server = two_answers();
    let builder = || {
        detoxify_sh::blocking::Detoxify::builder()
            .api_key("dtx_test")
            .base_url(&server.url)
    };
    let detoxify = builder().build().unwrap();
    let long = long_text();

    assert_eq!(detoxify.analyze(&long).unwrap(), result(0.9, 0.7));
    assert_eq!(
        detoxify.analyze_segments(&long).unwrap(),
        [result(0.9, 0.2), result(0.3, 0.7)]
    );
    assert_eq!(server.texts().concat(), long);
    let whole = builder().split_long_texts(false).build().unwrap();

    assert_eq!(whole.analyze_segments(&long).unwrap().len(), 1);
    assert_eq!(server.texts()[2], long);
}

#[cfg(feature = "blocking")]
#[test]
fn the_blocking_client_caches_too() {
    let server = Server::start(&[
        (503, r#"{"error":{"code":"overloaded","message":"Busy."}}"#),
        (200, SCORES),
    ]);
    let waits = Arc::new(Mutex::new(Vec::new()));
    let recorded = waits.clone();
    let detoxify = detoxify_sh::blocking::Detoxify::builder()
        .api_key("dtx_test")
        .base_url(&server.url)
        .sleep(move |wait| recorded.lock().unwrap().push(wait))
        .build()
        .unwrap();

    assert_eq!(detoxify.analyze("hello").unwrap().scores.toxicity, 0.5);
    detoxify.clone().analyze("hello").unwrap();
    assert_eq!(server.count(), 2);
    assert_eq!(waits.lock().unwrap().len(), 1);
}

const EXPIRED: &str = r#"{"error":{"code":"publishable_key_expired","message":"Expired."}}"#;

/// A server that calls the key ending `first` expired and accepts any other.
fn first_key_expired() -> Server {
    Server::answering(|_, authorization| {
        if authorization.is_some_and(|sent| sent.ends_with("first")) {
            (401, EXPIRED.to_string())
        } else {
            (200, SCORES.to_string())
        }
    })
}

type FetchingKey = std::pin::Pin<Box<dyn Future<Output = Result<String, std::io::Error>> + Send>>;

/// A key function that hands out `dtxp_first`, `dtxp_second` and so on, slowly enough for
/// calls made together to overlap, and the count of its calls.
fn slow_keys() -> (
    Arc<AtomicUsize>,
    impl Fn() -> FetchingKey + Send + Sync + 'static,
) {
    let fetches = Arc::new(AtomicUsize::new(0));
    let counted = fetches.clone();

    (fetches, move || {
        let fetch = counted.fetch_add(1, Ordering::SeqCst);

        Box::pin(async move {
            tokio::time::sleep(Duration::from_millis(20)).await;
            Ok(format!(
                "dtxp_{}",
                ["first", "second", "third"][fetch.min(2)]
            ))
        })
    })
}

fn in_app(server: &Server) -> detoxify_sh::Builder {
    Detoxify::builder()
        .mode(Mode::Client)
        .base_url(&server.url)
        .sleep(|_| async {})
}

/// The refusal a builder gives, as the error a call would give.
fn refusal<C>(built: Result<C, BuildError>) -> Error {
    match built {
        Ok(_) => panic!("the settings were accepted"),
        Err(refused) => {
            assert!(matches!(refused, BuildError::InvalidConfiguration(_)));
            refused.into()
        }
    }
}

#[test]
fn each_mode_refuses_the_other_modes_keys_without_repeating_them() {
    let api_key = "dtx_secret_api_key";
    let publishable = "dtxp_secret_publishable_key";
    let refused = [
        refusal(
            Detoxify::builder()
                .mode(Mode::Client)
                .api_key(api_key)
                .build(),
        ),
        refusal(
            Detoxify::builder()
                .mode(Mode::Client)
                .publishable_key(api_key)
                .build(),
        ),
        refusal(Detoxify::builder().api_key(publishable).build()),
        refusal(
            Detoxify::builder()
                .api_key(api_key)
                .publishable_key(publishable)
                .build(),
        ),
        refusal(
            Detoxify::builder()
                .api_key(api_key)
                .publishable_key_fn(|| async { Ok::<_, std::io::Error>(String::new()) })
                .build(),
        ),
        refusal(
            Detoxify::builder()
                .api_key(api_key)
                .device_key(device_key())
                .build(),
        ),
    ];

    for error in refused {
        assert!(matches!(error, Error::Api(_)));
        assert_eq!(error.code(), Some("invalid_configuration"));
        assert_eq!(error.status(), None);
        let forms = format!("{error} {error:?}");

        assert!(
            !forms.contains(api_key) && !forms.contains(publishable),
            "{forms}"
        );
    }
    // A client in client mode says nothing of its key either.
    let client = Detoxify::builder()
        .mode(Mode::Client)
        .publishable_key(publishable)
        .build()
        .unwrap();

    assert!(!format!("{client:?}").contains(publishable));
    assert!(format!("{client:?}").contains("mode: Client"));
}

#[tokio::test]
async fn a_publishable_key_means_client_mode_unless_the_mode_says_otherwise() {
    let server = Server::start(&[(200, SCORES)]);
    // Client mode: the key is the credential, and the client cannot mint.
    let given = Detoxify::builder()
        .base_url(&server.url)
        .publishable_key("dtxp_first")
        .build()
        .unwrap();

    assert!(format!("{given:?}").contains("mode: Client"));
    given.analyze("hello").await.unwrap();
    assert_eq!(
        server.authorization(0).as_deref(),
        Some("Bearer dtxp_first")
    );
    let error = given
        .create_publishable_key(Default::default())
        .await
        .unwrap_err();

    assert_eq!(error.code(), Some("invalid_configuration"));

    let fetched = Detoxify::builder()
        .publishable_key_fn(|| async { Ok::<_, std::io::Error>(String::new()) })
        .build()
        .unwrap();
    let on_a_device = Detoxify::builder()
        .device_key(device_key())
        .build()
        .unwrap();
    let neither = Detoxify::builder().no_api_key().build().unwrap();

    assert!(format!("{fetched:?}").contains("mode: Client"));
    assert!(format!("{on_a_device:?}").contains("mode: Client"));
    assert!(format!("{neither:?}").contains("mode: Server"));

    // Told it is on a server, it still refuses each of them.
    let told = || Detoxify::builder().mode(Mode::Server).no_api_key();
    let refused = [
        refusal(told().publishable_key("dtxp_first").build()),
        refusal(
            told()
                .publishable_key_fn(|| async { Ok::<_, std::io::Error>(String::new()) })
                .build(),
        ),
        refusal(told().device_key(device_key()).build()),
    ];

    for error in refused {
        assert_eq!(error.code(), Some("invalid_configuration"));
    }
}

#[tokio::test]
async fn client_mode_cannot_mint_and_server_mode_needs_a_key_to() {
    let server = Server::start(&[(200, SCORES)]);
    let in_app = in_app(&server)
        .publishable_key("dtxp_first")
        .build()
        .unwrap();
    let anonymous = Detoxify::builder()
        .no_api_key()
        .base_url(&server.url)
        .build()
        .unwrap();

    for error in [
        in_app
            .create_publishable_key(PublishableKeyParams::default())
            .await
            .unwrap_err(),
        anonymous
            .create_publishable_key(PublishableKeyParams::default())
            .await
            .unwrap_err(),
    ] {
        assert_eq!(error.code(), Some("invalid_configuration"));
    }
    assert_eq!(server.count(), 0);
}

#[tokio::test]
async fn a_minted_key_stays_out_of_debug_output() {
    let server = Server::start(&[(
        200,
        r#"{"id":"pk_1","publishable_key":"dtxp_minted_key","expires_at":"2030-01-01T00:00:00.000Z","allowed_origins":null,"device_key":null,"max_units":200,"label":null}"#,
    )]);
    let minted = client(&server)
        .build()
        .unwrap()
        .create_publishable_key(PublishableKeyParams {
            max_units: Some(200),
            ..Default::default()
        })
        .await
        .unwrap();

    assert_eq!(minted.key, "dtxp_minted_key");
    assert_eq!(minted.max_units, Some(200));
    assert!(!format!("{minted:?}").contains("dtxp_minted_key"));
    assert_eq!(server.requests.lock().unwrap()[0].1, r#"{"max_units":200}"#);
}

#[tokio::test]
async fn a_key_is_fetched_once_for_calls_made_together_and_kept_for_later_ones() {
    let server = Server::start(&[(200, SCORES)]);
    let (fetches, keys) = slow_keys();
    let detoxify = in_app(&server).publishable_key_fn(keys).build().unwrap();
    let (one, two) = tokio::join!(detoxify.analyze("one"), detoxify.analyze("two"));

    one.unwrap();
    two.unwrap();
    detoxify.clone().analyze("three").await.unwrap();
    assert_eq!(fetches.load(Ordering::SeqCst), 1);
    for request in 0..3 {
        assert_eq!(
            server.authorization(request).as_deref(),
            Some("Bearer dtxp_first")
        );
    }
}

#[tokio::test]
async fn an_expired_key_is_replaced_once_for_calls_that_find_it_expired_together() {
    let server = first_key_expired();
    let (fetches, keys) = slow_keys();
    let detoxify = in_app(&server).publishable_key_fn(keys).build().unwrap();
    let (one, two) = tokio::join!(detoxify.analyze("one"), detoxify.analyze("two"));

    one.unwrap();
    two.unwrap();
    assert_eq!(fetches.load(Ordering::SeqCst), 2);
    assert_eq!(server.count(), 4);
}

#[tokio::test]
async fn a_key_given_with_a_key_function_is_used_until_it_expires() {
    let server = Server::answering(|_, authorization| {
        if authorization == Some("Bearer dtxp_given") {
            (401, EXPIRED.to_string())
        } else {
            (200, SCORES.to_string())
        }
    });
    let (fetches, keys) = slow_keys();
    let detoxify = in_app(&server)
        .publishable_key("dtxp_given")
        .publishable_key_fn(keys)
        .build()
        .unwrap();

    detoxify.analyze("one").await.unwrap();
    assert_eq!(
        server.authorization(0).as_deref(),
        Some("Bearer dtxp_given")
    );
    assert_eq!(
        server.authorization(1).as_deref(),
        Some("Bearer dtxp_first")
    );
    assert_eq!(fetches.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn an_api_key_from_the_key_function_is_refused_and_not_sent() {
    let server = Server::start(&[(200, SCORES)]);
    let detoxify = in_app(&server)
        .publishable_key_fn(|| async { Ok::<_, std::io::Error>("dtx_secret_api_key".to_string()) })
        .build()
        .unwrap();
    let error = detoxify.analyze("hello").await.unwrap_err();

    assert_eq!(error.code(), Some("invalid_configuration"));
    assert_eq!(error.status(), None);
    assert!(!format!("{error} {error:?}").contains("dtx_secret_api_key"));
    assert_eq!(server.count(), 0);
}

#[tokio::test]
async fn what_the_key_function_returns_as_its_error_is_passed_on_and_it_is_asked_again() {
    let server = Server::start(&[(200, SCORES)]);
    let fetches = Arc::new(AtomicUsize::new(0));
    let counted = fetches.clone();
    let detoxify = in_app(&server)
        .publishable_key_fn(move || {
            let fetch = counted.fetch_add(1, Ordering::SeqCst);

            async move {
                if fetch == 0 {
                    Err(std::io::Error::other("the session has ended"))
                } else {
                    Ok("dtxp_first".to_string())
                }
            }
        })
        .build()
        .unwrap();
    let error = detoxify.analyze("hello").await.unwrap_err();

    assert_eq!((error.code(), error.status()), (None, None));
    assert_eq!(error.message(), "the session has ended");
    assert_eq!(error.to_string(), "the session has ended");
    let Error::Callback(error) = error else {
        panic!("{error:?}");
    };

    assert!(error.get_ref().is::<std::io::Error>());
    assert!(error.into_inner().downcast::<std::io::Error>().is_ok());
    assert_eq!(server.count(), 0);
    detoxify.analyze("hello").await.unwrap();
    assert_eq!(fetches.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn an_expired_fixed_key_is_an_authentication_error() {
    let server = first_key_expired();
    let detoxify = in_app(&server)
        .publishable_key("dtxp_first")
        .build()
        .unwrap();
    let error = detoxify.analyze("hello").await.unwrap_err();

    assert!(matches!(error, Error::Authentication(_)));
    assert_eq!(error.code(), Some("publishable_key_expired"));
    assert_eq!(server.count(), 1);
}

/// A device key whose signer only counts: these tests are about when a proof is made. The
/// conformance runner signs real ones, which its server verifies.
fn device_key() -> DeviceKey {
    DeviceKey::new([1; 32], [2; 32], |_| Ok::<_, std::io::Error>([7; 64]))
}

#[tokio::test]
async fn a_device_key_signs_every_request_that_carries_a_key_and_no_other() {
    let server = Server::start(&[(200, SCORES)]);
    let locked = in_app(&server)
        .publishable_key("dtxp_first")
        .device_key(device_key())
        .build()
        .unwrap();
    let anonymous = in_app(&server).device_key(device_key()).build().unwrap();

    locked.analyze("one").await.unwrap();
    locked.analyze("two").await.unwrap();
    anonymous.analyze("three").await.unwrap();
    let proofs: Vec<Option<String>> = (0..3)
        .map(|request| server.header(request, "dpop"))
        .collect();

    assert_eq!(proofs[0].as_ref().unwrap().split('.').count(), 3);
    assert_ne!(proofs[0], proofs[1], "a new proof for every request");
    assert_eq!(proofs[2], None);
    assert_eq!(server.authorization(2), None);
}

#[tokio::test]
async fn a_signer_that_fails_is_the_calls_error_and_nothing_is_sent() {
    let server = Server::start(&[(200, SCORES)]);
    let detoxify = in_app(&server)
        .publishable_key("dtxp_first")
        .device_key(DeviceKey::new([1; 32], [2; 32], |_| {
            Err::<[u8; 64], _>(std::io::Error::other("the keystore is locked"))
        }))
        .build()
        .unwrap();
    let error = detoxify.analyze("hello").await.unwrap_err();

    assert!(matches!(error, Error::Callback(_)));
    assert_eq!(error.message(), "the keystore is locked");
    assert_eq!(server.count(), 0);
}

#[cfg(feature = "blocking")]
#[test]
fn the_blocking_client_shares_one_fetch_between_threads_and_replaces_an_expired_key() {
    let server = first_key_expired();
    let fetches = Arc::new(AtomicUsize::new(0));
    let counted = fetches.clone();
    let detoxify = detoxify_sh::blocking::Detoxify::builder()
        .mode(Mode::Client)
        .base_url(&server.url)
        .publishable_key_fn(move || {
            let fetch = counted.fetch_add(1, Ordering::SeqCst);

            std::thread::sleep(Duration::from_millis(20));
            Ok::<_, std::io::Error>(format!("dtxp_{}", ["first", "second"][fetch.min(1)]))
        })
        .build()
        .unwrap();

    std::thread::scope(|scope| {
        for text in ["one", "two"] {
            let detoxify = detoxify.clone();

            scope.spawn(move || detoxify.analyze(text).unwrap());
        }
    });
    assert_eq!(fetches.load(Ordering::SeqCst), 2);
    assert_eq!(server.count(), 4);
}

const ACCEPTED: &str = r#"{"id":"abc","status":"pending","environment":"production"}"#;
const PENDING: &str = r#"{"id":"abc","status":"pending"}"#;
const COMPLETED: &str = r#"{"id":"abc","status":"completed","result":{"model":"original","scores":{"toxicity":0.5,"severe_toxicity":0.1,"obscene":0.1,"threat":0.1,"insult":0.1,"identity_attack":0.1}}}"#;
const FAILED: &str =
    r#"{"id":"abc","status":"failed","error":{"code":"analysis_timeout","message":"Too slow."}}"#;

fn accepted() -> Submission {
    Submission {
        id: "abc".to_string(),
        status: "pending".to_string(),
        environment: "production".to_string(),
    }
}

/// The environment each request named, in the order they arrived; `None` for one that named
/// none.
fn environments(server: &Server) -> Vec<Option<String>> {
    server
        .bodies()
        .iter()
        .map(|body| body["environment"].as_str().map(str::to_string))
        .collect()
}

#[tokio::test]
async fn submit_is_never_answered_from_the_cache_and_never_fills_it() {
    let server = Server::start(&[
        (200, SCORES),
        (202, ACCEPTED),
        (202, ACCEPTED),
        (202, ACCEPTED),
        (200, SCORES),
    ]);
    let detoxify = client(&server).build().unwrap();
    let production = Some("production".to_string());

    // A result in the cache is not an answer to submit: the call must reach the API.
    detoxify.analyze("hello").await.unwrap();
    assert_eq!(
        detoxify.submit("hello", "production").await.unwrap(),
        accepted()
    );
    detoxify.submit("hello", "production").await.unwrap();
    assert_eq!(
        environments(&server),
        [None, production.clone(), production.clone()]
    );
    // And a submission is not a result: analyze of a text only submitted still asks.
    detoxify.submit("another", "production").await.unwrap();
    detoxify.analyze("another").await.unwrap();
    assert_eq!(environments(&server)[3..], [production, None]);
    // What was analyzed is still kept.
    detoxify.analyze("hello").await.unwrap();
    assert_eq!(server.count(), 5);
}

#[tokio::test]
async fn submit_sends_the_text_the_model_in_force_and_the_environment_and_nothing_else() {
    let server = Server::start(&[(202, ACCEPTED)]);
    let detoxify = client(&server).model("granite").build().unwrap();

    detoxify.submit("hello", "production").await.unwrap();
    detoxify
        .submit_with("hello", "development", with_model("unbiased"))
        .await
        .unwrap();
    assert_eq!(
        server.bodies(),
        [
            serde_json::json!({ "text": "hello", "model": "granite", "environment": "production" }),
            serde_json::json!({ "text": "hello", "model": "unbiased", "environment": "development" }),
        ]
    );
    assert_eq!(
        server.header(0, "request-line").as_deref(),
        Some("POST /v1/analyze HTTP/1.1")
    );
    assert_eq!(
        server.header(0, "content-type").as_deref(),
        Some("application/json")
    );
}

#[tokio::test]
async fn submit_large_cuts_a_long_text_whatever_split_long_texts_says_and_submit_never_does() {
    let server = Server::start(&[(202, ACCEPTED)]);
    let detoxify = client(&server).split_long_texts(false).build().unwrap();
    let text = long_text();
    let submissions = detoxify.submit_large(&text, "production").await.unwrap();

    assert!(submissions.len() > 1);
    assert_eq!(submissions.len(), server.count());
    assert!(text.starts_with(&server.texts().concat()));
    assert!(
        server
            .texts()
            .iter()
            .all(|segment| segment.encode_utf16().count() <= MAX_TEXT_LENGTH)
    );
    // The same text through submit is one request, whole, with splitting on too.
    let whole = Server::start(&[(202, ACCEPTED)]);
    let detoxify = client(&whole).build().unwrap();

    detoxify.submit(&text, "production").await.unwrap();
    assert_eq!(whole.texts(), [text]);
}

#[tokio::test]
async fn a_result_is_asked_for_with_a_get_that_has_no_body_and_no_content_type() {
    let server = Server::start(&[(200, PENDING), (200, COMPLETED), (200, FAILED)]);
    let detoxify = client(&server).build().unwrap();

    assert_eq!(
        detoxify.get_result("abc").await.unwrap(),
        AsyncResult::Pending {
            id: "abc".to_string()
        }
    );
    assert_eq!(
        server.header(0, "request-line").as_deref(),
        Some("GET /v1/results/abc HTTP/1.1")
    );
    assert_eq!(server.requests.lock().unwrap()[0].1, "");
    assert_eq!(server.header(0, "content-type"), None);
    assert_eq!(server.header(0, "content-length"), None);
    assert_eq!(server.authorization(0).as_deref(), Some("Bearer dtx_test"));
    assert!(
        server
            .header(0, "user-agent")
            .is_some_and(|agent| agent.starts_with("detoxify-sh-rust/"))
    );
    // A result is never kept: the same id is asked for again, and answers as it then stands.
    let completed = detoxify.get_result("abc").await.unwrap();

    assert_eq!((completed.id(), completed.status()), ("abc", "completed"));
    assert!(matches!(
        completed,
        AsyncResult::Completed { result, .. }
            if result.model == "original" && result.scores.toxicity == 0.5
    ));
    // A failed result is returned, not an error.
    assert_eq!(
        detoxify.get_result("abc").await.unwrap(),
        AsyncResult::Failed {
            id: "abc".to_string(),
            error: ResultError {
                code: "analysis_timeout".to_string(),
                message: "Too slow.".to_string()
            }
        }
    );
    assert_eq!(server.count(), 3);
}

#[tokio::test]
async fn an_id_is_one_segment_of_the_path_whatever_it_holds() {
    let server = Server::start(&[(200, PENDING)]);
    let detoxify = client(&server).build().unwrap();

    detoxify.get_result("a/b c?é#%-._~!'()*").await.unwrap();
    assert_eq!(
        server.header(0, "request-line").as_deref(),
        Some("GET /v1/results/a%2Fb%20c%3F%C3%A9%23%25-._~%21%27%28%29%2A HTTP/1.1")
    );
}

#[tokio::test]
async fn a_call_that_names_no_environment_or_no_id_is_refused_before_sending() {
    let server = Server::start(&[(202, ACCEPTED)]);
    let detoxify = client(&server).build().unwrap();
    let refused = [
        detoxify.submit("hello", "").await.map(drop),
        detoxify.submit_large("hello", "").await.map(drop),
        detoxify
            .submit_with("hello", "production", with_model(""))
            .await
            .map(drop),
        detoxify.get_result("").await.map(drop),
        detoxify.wait_for_result("").await.map(drop),
    ];

    for outcome in refused {
        let error = outcome.unwrap_err();

        assert!(matches!(error, Error::Api(_)), "{error:?}");
        assert_eq!(
            (error.code(), error.status()),
            (Some("invalid_configuration"), None)
        );
    }
    assert_eq!(server.count(), 0);
}

#[tokio::test]
async fn client_mode_makes_no_asynchronous_call_and_says_why() {
    let server = Server::start(&[(202, ACCEPTED)]);
    let detoxify = in_app(&server)
        .publishable_key("dtxp_secret_key")
        .build()
        .unwrap();
    let refused = [
        detoxify.submit("hello", "production").await.map(drop),
        detoxify.submit_large("hello", "production").await.map(drop),
        detoxify.get_result("abc").await.map(drop),
        detoxify.wait_for_result("abc").await.map(drop),
    ];

    for outcome in refused {
        let error = outcome.unwrap_err();

        assert_eq!(error.code(), Some("invalid_configuration"));
        assert!(error.message().contains("on your server"), "{error}");
        assert!(!format!("{error} {error:?}").contains("dtxp_secret_key"));
    }
    assert_eq!(server.count(), 0);
}

#[tokio::test]
async fn waiting_asks_until_the_result_is_no_longer_pending_through_the_clients_sleep() {
    let server = Server::start(&[(200, PENDING), (200, PENDING), (200, COMPLETED)]);
    let waits = Arc::new(Mutex::new(Vec::new()));
    let recorded = waits.clone();
    let detoxify = client(&server)
        .sleep(move |wait| {
            recorded.lock().unwrap().push(wait);
            async {}
        })
        .build()
        .unwrap();
    let result = detoxify.wait_for_result("abc").await.unwrap();

    assert_eq!(result.status(), "completed");
    assert_eq!(
        *waits.lock().unwrap(),
        [Duration::from_millis(500), Duration::from_secs(1)]
    );
    assert_eq!(server.count(), 3);
}

#[tokio::test]
async fn the_wait_stops_when_its_future_is_dropped() {
    let server = Server::start(&[(200, PENDING)]);
    // A sleep that never ends: only cancelling ends this wait.
    let detoxify = client(&server)
        .sleep(|_| std::future::pending())
        .build()
        .unwrap();
    let waiting = detoxify.wait_for_result("abc");

    assert!(
        tokio::time::timeout(Duration::from_millis(200), waiting)
            .await
            .is_err()
    );
    // Asked once, and nothing more once dropped.
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(server.count(), 1);
}

#[tokio::test]
async fn giving_up_on_a_result_says_how_long_was_waited() {
    let server = Server::start(&[(200, PENDING)]);
    let detoxify = client(&server).build().unwrap();
    let error = detoxify
        .wait_for_result_with("abc", Duration::from_secs(1))
        .await
        .unwrap_err();

    assert!(matches!(error, Error::Api(_)), "{error:?}");
    assert_eq!((error.code(), error.status()), (Some("wait_timeout"), None));
    assert!(error.message().contains("0.5 seconds"), "{error}");
    // Asked, waited half a second, asked: the next wait (1 s) would pass the limit.
    assert_eq!(server.count(), 2);
    // With no time to wait at all it asks once.
    let error = detoxify
        .wait_for_result_with("abc", Duration::ZERO)
        .await
        .unwrap_err();

    assert_eq!(error.code(), Some("wait_timeout"));
    assert_eq!(server.count(), 3);
}

#[tokio::test]
async fn an_asynchronous_call_the_plan_lacks_is_a_permission_error() {
    let server = Server::start(&[(
        403,
        r#"{"error":{"code":"plan_required","message":"Subscribe.","help_url":"https://console.example.test/plan/"}}"#,
    )]);
    let detoxify = client(&server).build().unwrap();
    let error = detoxify.submit("hello", "production").await.unwrap_err();

    assert!(matches!(error, Error::PermissionDenied(_)), "{error:?}");
    assert_eq!(error.code(), Some("plan_required"));
    assert_eq!(error.help_url(), Some("https://console.example.test/plan/"));
    assert_eq!(server.count(), 1);
}

#[cfg(feature = "blocking")]
#[test]
fn the_blocking_client_submits_fetches_and_waits_too() {
    let server = Server::start(&[
        (200, SCORES),
        (202, ACCEPTED),
        (200, PENDING),
        (200, PENDING),
        (200, FAILED),
        (200, PENDING),
    ]);
    let waits = Arc::new(Mutex::new(Vec::new()));
    let recorded = waits.clone();
    let detoxify = detoxify_sh::blocking::Detoxify::builder()
        .api_key("dtx_test")
        .base_url(&server.url)
        .sleep(move |wait| recorded.lock().unwrap().push(wait))
        .build()
        .unwrap();

    // Not from the cache, and with no content type on the GET.
    detoxify.analyze("hello").unwrap();
    assert_eq!(detoxify.submit("hello", "production").unwrap(), accepted());
    assert_eq!(
        detoxify.submit_large("hello", "").unwrap_err().code(),
        Some("invalid_configuration")
    );
    let result = detoxify.wait_for_result("abc").unwrap();

    assert!(matches!(
        result,
        AsyncResult::Failed { error, .. } if error.code == "analysis_timeout"
    ));
    assert_eq!(
        *waits.lock().unwrap(),
        [Duration::from_millis(500), Duration::from_secs(1)]
    );
    assert_eq!(
        server.header(2, "request-line").as_deref(),
        Some("GET /v1/results/abc HTTP/1.1")
    );
    assert_eq!(server.header(2, "content-type"), None);
    assert_eq!(
        server.header(1, "content-type").as_deref(),
        Some("application/json")
    );
    let error = detoxify
        .wait_for_result_with("abc", Duration::from_millis(400))
        .unwrap_err();

    assert_eq!((error.code(), error.status()), (Some("wait_timeout"), None));
    assert!(error.message().contains("after 0 seconds"), "{error}");
    assert_eq!(server.count(), 6);
}

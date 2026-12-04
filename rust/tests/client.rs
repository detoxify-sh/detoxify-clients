//! The client's own behaviour beyond the conformance cases: chiefly the result cache, which
//! conformance does not cover, and how a long text's segments meet it. Each test talks to a small scripted server on a real socket.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use detoxify_sh::{AnalyzeResult, CacheOptions, Detoxify, Error, MAX_TEXT_LENGTH, Scores};

const SCORES: &str = r#"{"model":"original","scores":{"toxicity":0.5,"severe_toxicity":0.1,"obscene":0.1,"threat":0.1,"insult":0.1,"identity_attack":0.1}}"#;

/// One recorded request: its headers, names lowercased, and its body.
type Recorded = (Vec<(String, String)>, String);

/// A server that answers each request with the next of `responses` (the last repeating), and
/// records the requests: their headers, lowercased, and bodies.
struct Server {
    url: String,
    requests: Arc<Mutex<Vec<Recorded>>>,
}

impl Server {
    fn start(responses: &[(u16, &str)]) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let recorded = requests.clone();
        let responses: Vec<(u16, String)> = responses
            .iter()
            .map(|(status, body)| (*status, body.to_string()))
            .collect();
        let served = AtomicUsize::new(0);

        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut stream) = stream else { return };
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut headers = Vec::new();
                let mut line = String::new();

                reader.read_line(&mut line).unwrap();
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
                let mut body = vec![0; length];

                reader.read_exact(&mut body).unwrap();
                recorded
                    .lock()
                    .unwrap()
                    .push((headers, String::from_utf8(body).unwrap()));
                let index = served
                    .fetch_add(1, Ordering::SeqCst)
                    .min(responses.len() - 1);
                let (status, body) = &responses[index];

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
        self.requests.lock().unwrap()[request]
            .0
            .iter()
            .find(|(name, _)| name == "authorization")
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

fn scores(toxicity: f64, insult: f64) -> Scores {
    Scores {
        toxicity,
        severe_toxicity: 0.1,
        obscene: 0.1,
        threat: 0.1,
        insult,
        identity_attack: 0.1,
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

/// 31,000 characters: two segments, the first ending after its last whole sentence.
fn long_text() -> String {
    format!(
        "{}{}",
        "First part. ".repeat(1_500),
        "Second part. ".repeat(1_000)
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
    let long = format!("{}{}", long_text(), "Third part. ".repeat(2_000));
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

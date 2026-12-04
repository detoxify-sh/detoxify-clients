//! Plays every case in conformance/cases.json against this client: the async one, and
//! the blocking one when the `blocking` feature is on. The rules for a runner are at the top of
//! that file.
//!
//! The server is `node ../conformance/server.mjs`, given by `DETOXIFY_CONFORMANCE_URL`; without
//! it the test passes, saying it was skipped, so a plain `cargo test` works anywhere.
//!
//! Everything runs in this one test, in order, because a case may set `DETOXIFY_API_KEY` and
//! the environment is shared by every thread of the process.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use detoxify_sh::Error;
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug)]
enum Flavor {
    Async,
    #[cfg(feature = "blocking")]
    Blocking,
}

#[test]
fn conformance() {
    let Some(server) = std::env::var("DETOXIFY_CONFORMANCE_URL")
        .ok()
        .filter(|url| !url.is_empty())
    else {
        eprintln!("conformance: skipped, DETOXIFY_CONFORMANCE_URL is not set");
        return;
    };
    let server = server.trim_end_matches('/').to_string();
    let file = concat!(env!("CARGO_MANIFEST_DIR"), "/../conformance/cases.json");
    let suite: Value = serde_json::from_str(&std::fs::read_to_string(file).unwrap()).unwrap();
    let api_key = suite["apiKey"].as_str().unwrap().to_string();
    let user_agent = regex::Regex::new(suite["userAgent"].as_str().unwrap()).unwrap();
    let cases = suite["cases"].as_array().unwrap();

    assert_eq!(
        Some(detoxify_sh::MAX_TEXT_LENGTH as u64),
        suite["maxTextLength"].as_u64(),
        "MAX_TEXT_LENGTH is the API's longest text"
    );
    let saved_key = std::env::var("DETOXIFY_API_KEY").ok();
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let mut failures = Vec::new();
    let mut passed = 0;
    let flavors = [
        Flavor::Async,
        #[cfg(feature = "blocking")]
        Flavor::Blocking,
    ];

    for flavor in flavors {
        for case in cases {
            let name = case["name"].as_str().unwrap();
            let problems = play(flavor, case, &server, &api_key, &user_agent, &runtime);

            if problems.is_empty() {
                passed += 1;
            } else {
                failures.push(format!("{flavor:?} {name}:\n  {}", problems.join("\n  ")));
            }
        }
    }
    set_key(saved_key.as_deref());
    eprintln!(
        "conformance: {passed} of {} passed ({} cases, {} clients)",
        cases.len() * flavors.len(),
        cases.len(),
        flavors.len()
    );
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

fn set_key(key: Option<&str>) {
    // SAFETY: this test is the only one in its binary, and runs the cases one at a time, so no
    // other thread reads the environment while it changes.
    unsafe {
        match key {
            Some(key) => std::env::set_var("DETOXIFY_API_KEY", key),
            None => std::env::remove_var("DETOXIFY_API_KEY"),
        }
    }
}

/// Plays one case and lists what differed from what it expects.
fn play(
    flavor: Flavor,
    case: &Value,
    server: &str,
    api_key: &str,
    user_agent: &regex::Regex,
    runtime: &tokio::runtime::Runtime,
) -> Vec<String> {
    let name = case["name"].as_str().unwrap();
    let options = &case["client"];
    let expect = &case["expect"];
    // A case's text: its `text`, then each of its `repeat` runs.
    let mut text = case["text"].as_str().unwrap().to_string();

    for run in case["repeat"].as_array().into_iter().flatten() {
        text.push_str(
            &run["unit"]
                .as_str()
                .unwrap()
                .repeat(run["times"].as_u64().unwrap() as usize),
        );
    }
    let text = text.as_str();
    let by_segment = case["method"] == "analyzeSegments";
    let mut problems = Vec::new();

    control(server, "DELETE", name);
    set_key(case["env"]["DETOXIFY_API_KEY"].as_str());

    let base_url = if case["connect"] == "refused" {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();

        drop(listener);
        format!("http://127.0.0.1:{port}")
    } else {
        format!("{server}/case/{name}")
    };
    let delays = Arc::new(Mutex::new(Vec::<f64>::new()));

    macro_rules! configure {
        ($builder:expr) => {{
            let mut builder = $builder.base_url(base_url.as_str());

            if let Some(key) = options["apiKey"].as_str() {
                builder = builder.api_key(key);
            }
            if let Some(retries) = options["maxRetries"].as_u64() {
                builder = builder.max_retries(retries as u32);
            }
            if let Some(milliseconds) = options["timeoutMs"].as_u64() {
                builder = builder.timeout(Duration::from_millis(milliseconds));
            }
            if let Some(split) = options["splitLongTexts"].as_bool() {
                builder = builder.split_long_texts(split);
            }
            builder
        }};
    }

    // What the call returned, as the JSON the case states it in.
    let outcome: Result<Value, Error> = match flavor {
        Flavor::Async => {
            let recorded = delays.clone();
            let client = configure!(detoxify_sh::Detoxify::builder())
                .sleep(move |duration| {
                    recorded.lock().unwrap().push(duration.as_secs_f64());
                    async {}
                })
                .build()
                .unwrap();

            runtime.block_on(async {
                if by_segment {
                    client.analyze_segments(text).await.map(|list| json!(list))
                } else {
                    client.analyze(text).await.map(|result| json!(result))
                }
            })
        }
        #[cfg(feature = "blocking")]
        Flavor::Blocking => {
            let recorded = delays.clone();
            let client = configure!(detoxify_sh::blocking::Detoxify::builder())
                .sleep(move |duration| recorded.lock().unwrap().push(duration.as_secs_f64()))
                .build()
                .unwrap();

            if by_segment {
                client.analyze_segments(text).map(|list| json!(list))
            } else {
                client.analyze(text).map(|result| json!(result))
            }
        }
    };

    // The outcome.
    match (&outcome, &expect["error"]) {
        (Ok(actual), Value::Null) => {
            let expected = &expect[if by_segment { "results" } else { "result" }];

            if !same(actual, expected) {
                problems.push(format!("result {actual}, expected {expected}"));
            }
        }
        (Ok(result), expected) => {
            problems.push(format!("succeeded with {result}, expected {expected}"));
        }
        (Err(error), Value::Null) => problems.push(format!("failed with {error:?}")),
        (Err(error), expected) => {
            let mut actual = json!({
                "class": class_of(error),
                "code": error.code(),
                "status": error.status(),
                "helpUrl": error.help_url(),
                "details": error.details(),
                "retryAfter": error.retry_after().map(|wait| wait.as_secs()),
            });

            if expected.get("message").is_some() {
                actual["message"] = json!(error.message());
            }
            if !same(&actual, expected) {
                problems.push(format!("error {actual}, expected {expected}"));
            }
            if leaks(error, api_key) {
                problems.push("the error's string form holds the API key".to_string());
            }
        }
    }

    // The waits before each retry.
    let delays = delays.lock().unwrap().clone();
    let planned = expect["delays"].as_array().cloned().unwrap_or_default();
    let reduced: Vec<Value> = delays
        .iter()
        .enumerate()
        .map(|(retry, &seconds)| {
            let base = 2f64.powi(retry as i32);

            if planned.get(retry).is_some_and(|plan| plan == "backoff")
                && seconds >= 0.25 * base
                && seconds <= 0.75 * base
            {
                json!("backoff")
            } else {
                json!(seconds)
            }
        })
        .collect();

    if !same(
        &Value::Array(reduced.clone()),
        &Value::Array(planned.clone()),
    ) {
        problems.push(format!("delays {delays:?}, expected {planned:?}"));
    }

    // The requests the server saw.
    let requests = control(server, "GET", name);
    let requests = requests.as_array().unwrap();

    if !expect["attempts"].is_null() && Some(requests.len() as u64) != expect["attempts"].as_u64() {
        problems.push(format!(
            "{} attempts, expected {}",
            requests.len(),
            expect["attempts"]
        ));
    }
    if let Some(wanted) = expect["request"].get("authorization") {
        let sent = requests
            .first()
            .map_or(&Value::Null, |first| &first["headers"]["authorization"]);

        if sent != wanted {
            problems.push(format!("authorization {sent}, expected {wanted}"));
        }
    }
    let mut sent = Vec::new();

    for (index, request) in requests.iter().enumerate() {
        let headers = &request["headers"];
        let body: Option<Value> = request["body"]
            .as_str()
            .and_then(|body| serde_json::from_str(body).ok());
        let agent = headers["user-agent"].as_str().unwrap_or_default();

        if request["method"] != "POST" || request["path"] != "/v1/analyze" {
            problems.push(format!(
                "request {index}: {} {}",
                request["method"], request["path"]
            ));
        }
        if !headers["content-type"]
            .as_str()
            .is_some_and(|kind| kind.starts_with("application/json"))
        {
            problems.push(format!(
                "request {index}: content-type {}",
                headers["content-type"]
            ));
        }
        if !user_agent.is_match(agent) {
            problems.push(format!("request {index}: user-agent {agent:?}"));
        }
        // The body is exactly {text}: the case's text, or with `segments` one piece of it.
        match body.as_ref().and_then(Value::as_object) {
            Some(body)
                if body.len() == 1
                    && body["text"]
                        .as_str()
                        .is_some_and(|sent| !expect["segments"].is_null() || sent == text) =>
            {
                sent.push(body["text"].as_str().unwrap().to_string());
            }
            _ => problems.push(format!("request {index}: body {}", request["body"])),
        }
    }
    if let Some(segments) = expect["segments"].as_array() {
        let lengths: Vec<Value> = sent
            .iter()
            .map(|segment| json!(segment.encode_utf16().count()))
            .collect();

        if &lengths != segments {
            problems.push(format!("segments of {lengths:?}, expected {segments:?}"));
        }
        if !text.starts_with(&sent.concat()) {
            problems.push("the segments joined are not the start of the text".to_string());
        }
    }

    problems
}

/// The case's class name for a variant.
fn class_of(error: &Error) -> &'static str {
    match error {
        Error::InvalidRequest(_) => "InvalidRequestError",
        Error::Authentication(_) => "AuthenticationError",
        Error::QuotaExceeded(_) => "QuotaExceededError",
        Error::AccountSuspended(_) => "AccountSuspendedError",
        Error::RateLimit(_) => "RateLimitError",
        Error::ServiceUnavailable(_) => "ServiceUnavailableError",
        Error::Network(_) => "NetworkError",
        Error::Api(_) => "DetoxifyError",
        _ => "an unmapped variant",
    }
}

/// Whether the key appears in any string form of the error or of what caused it.
fn leaks(error: &Error, key: &str) -> bool {
    let mut forms = vec![format!("{error}"), format!("{error:?}")];
    let mut source = std::error::Error::source(error);

    while let Some(cause) = source {
        forms.push(format!("{cause} {cause:?}"));
        source = cause.source();
    }

    forms.iter().any(|form| form.contains(key))
}

/// JSON equality with numbers compared by value, so `1` and `1.0` agree.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(a), Value::Number(b)) => a.as_f64() == b.as_f64(),
        (Value::Array(a), Value::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same(a, b))
        }
        (Value::Object(a), Value::Object(b)) => {
            a.len() == b.len()
                && a.iter()
                    .all(|(key, a)| b.get(key).is_some_and(|b| same(a, b)))
        }
        (a, b) => a == b,
    }
}

/// `GET` or `DELETE /_requests/<name>` on the server, over a bare HTTP/1.0 connection so this
/// needs no HTTP client of its own.
fn control(server: &str, method: &str, name: &str) -> Value {
    let address = server.trim_start_matches("http://");
    let mut stream = TcpStream::connect(address).unwrap();

    write!(
        stream,
        "{method} /_requests/{name} HTTP/1.0\r\nHost: {address}\r\nConnection: close\r\n\r\n"
    )
    .unwrap();
    let mut response = String::new();

    stream.read_to_string(&mut response).unwrap();
    let (_, body) = response.split_once("\r\n\r\n").unwrap();

    serde_json::from_str(body).unwrap()
}

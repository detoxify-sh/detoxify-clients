//! Plays every case in conformance/cases.json against this client: the async one, and
//! the blocking one when the `blocking` feature is on. The rules for a runner are at the top of
//! that file.
//!
//! The server is `node ../conformance/server.mjs`, given by `DETOXIFY_CONFORMANCE_URL`; without
//! it the test passes, saying it was skipped, so a plain `cargo test` works anywhere.
//!
//! Everything runs in this one test, in order, because a case may set `DETOXIFY_API_KEY` and
//! the environment is shared by every thread of the process.

use std::convert::Infallible;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use detoxify_sh::{
    AnalyzeOptions, AsyncResult, DeviceKey, Error, Mode, PublishableKey, PublishableKeyParams,
};
use p256::ecdsa::signature::Signer;
use p256::ecdsa::{Signature, SigningKey};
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
    let limits: serde_json::Map<String, Value> = detoxify_sh::MAX_TEXT_LENGTHS
        .iter()
        .map(|&(model, limit)| (model.to_string(), json!(limit)))
        .collect();

    assert_eq!(
        Value::Object(limits),
        suite["maxTextLengths"],
        "MAX_TEXT_LENGTHS is each model's longest text"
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
    let mut text = case["text"].as_str().unwrap_or_default().to_string();

    for run in case["repeat"].as_array().into_iter().flatten() {
        text.push_str(
            &run["unit"]
                .as_str()
                .unwrap()
                .repeat(run["times"].as_u64().unwrap() as usize),
        );
    }
    let text = text.as_str();
    let method = case["method"].as_str().unwrap_or("analyze");
    let by_segment = method == "analyzeSegments";
    let minting = method == "createPublishableKey";
    // An asynchronous call hands a text to an environment; a result is fetched by its id.
    let submitting = matches!(method, "submit" | "submitLarge");
    let fetching = matches!(method, "getResult" | "waitForResult");
    let environment = case["environment"].as_str().unwrap_or_default();
    let id = case["id"].as_str().unwrap_or_default();
    let wait_timeout = case["waitTimeoutMs"].as_u64().map(Duration::from_millis);
    let params = PublishableKeyParams {
        expires_in: case["params"]["expiresIn"].as_u64(),
        allowed_origins: case["params"]["allowedOrigins"].as_array().map(|origins| {
            origins
                .iter()
                .map(|origin| origin.as_str().unwrap().to_string())
                .collect()
        }),
        device_key: case["params"]["deviceKey"].as_str().map(str::to_string),
        max_units: case["params"]["maxUnits"].as_u64(),
        label: case["params"]["label"].as_str().map(str::to_string),
    };
    // The keys a key function hands out, in order, the last repeating, and how often it ran.
    let keys: Option<Vec<String>> = options["publishableKeys"].as_array().map(|keys| {
        keys.iter()
            .map(|key| key.as_str().unwrap().to_string())
            .collect()
    });
    let key_fetches = Arc::new(AtomicUsize::new(0));
    let next_key = {
        let (keys, fetches) = (keys.clone().unwrap_or_default(), key_fetches.clone());

        move || keys[fetches.fetch_add(1, Ordering::SeqCst).min(keys.len() - 1)].clone()
    };
    let device_key = (options["deviceKey"] == true).then(device_key);
    // What the call says for itself: nothing, unless the case names a model for it.
    let call = || match case["call"]["model"].as_str() {
        Some(model) => AnalyzeOptions::new().model(model),
        None => AnalyzeOptions::new(),
    };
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

            // A case that names no mode is left for the client to work out: client mode
            // when it gives a publishable key, server mode otherwise.
            match options["mode"].as_str() {
                Some("client") => builder = builder.mode(Mode::Client),
                Some("server") => builder = builder.mode(Mode::Server),
                _ => {}
            }
            if let Some(key) = options["publishableKey"].as_str() {
                builder = builder.publishable_key(key);
            }
            if let Some(device_key) = device_key.clone() {
                builder = builder.device_key(device_key);
            }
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
            if let Some(model) = options["model"].as_str() {
                builder = builder.model(model);
            }
            builder
        }};
    }

    // What the call returned, as the JSON the case states it in. Building the client is part
    // of the case: a setup the client refuses is its outcome, as the error a call would give.
    let outcome: Result<Value, Error> = match flavor {
        Flavor::Async => {
            let recorded = delays.clone();
            let mut builder = configure!(detoxify_sh::Detoxify::builder()).sleep(move |duration| {
                recorded.lock().unwrap().push(duration.as_secs_f64());
                async {}
            });

            if keys.is_some() {
                builder = builder.publishable_key_fn(move || {
                    let key = next_key();

                    async move { Ok::<_, Infallible>(key) }
                });
            }
            match builder.build() {
                Err(refused) => Err(refused.into()),
                Ok(client) => runtime.block_on(async {
                    if minting {
                        client.create_publishable_key(params).await.map(minted)
                    } else if method == "submit" {
                        let submission = if case["call"].is_null() {
                            client.submit(text, environment).await
                        } else {
                            client.submit_with(text, environment, call()).await
                        };

                        submission.map(|submission| json!(submission))
                    } else if method == "submitLarge" {
                        let submissions = if case["call"].is_null() {
                            client.submit_large(text, environment).await
                        } else {
                            client.submit_large_with(text, environment, call()).await
                        };

                        submissions.map(|list| json!(list))
                    } else if method == "getResult" {
                        client.get_result(id).await.map(fetched)
                    } else if method == "waitForResult" {
                        let result = match wait_timeout {
                            Some(timeout) => client.wait_for_result_with(id, timeout).await,
                            None => client.wait_for_result(id).await,
                        };

                        result.map(fetched)
                    } else if case["call"].is_null() {
                        // A case with nothing to say for its call goes the short way.
                        if by_segment {
                            client.analyze_segments(text).await.map(|list| json!(list))
                        } else {
                            client.analyze(text).await.map(|result| json!(result))
                        }
                    } else if by_segment {
                        let results = client.analyze_segments_with(text, call()).await;

                        results.map(|list| json!(list))
                    } else {
                        let result = client.analyze_with(text, call()).await;

                        result.map(|result| json!(result))
                    }
                }),
            }
        }
        #[cfg(feature = "blocking")]
        Flavor::Blocking => {
            let recorded = delays.clone();
            let mut builder = configure!(detoxify_sh::blocking::Detoxify::builder())
                .sleep(move |duration| recorded.lock().unwrap().push(duration.as_secs_f64()));

            if keys.is_some() {
                builder = builder.publishable_key_fn(move || Ok::<_, Infallible>(next_key()));
            }
            match builder.build() {
                Err(refused) => Err(refused.into()),
                Ok(client) => {
                    if minting {
                        client.create_publishable_key(params).map(minted)
                    } else if method == "submit" {
                        let submission = if case["call"].is_null() {
                            client.submit(text, environment)
                        } else {
                            client.submit_with(text, environment, call())
                        };

                        submission.map(|submission| json!(submission))
                    } else if method == "submitLarge" {
                        let submissions = if case["call"].is_null() {
                            client.submit_large(text, environment)
                        } else {
                            client.submit_large_with(text, environment, call())
                        };

                        submissions.map(|list| json!(list))
                    } else if method == "getResult" {
                        client.get_result(id).map(fetched)
                    } else if method == "waitForResult" {
                        let result = match wait_timeout {
                            Some(timeout) => client.wait_for_result_with(id, timeout),
                            None => client.wait_for_result(id),
                        };

                        result.map(fetched)
                    } else if case["call"].is_null() {
                        if by_segment {
                            client.analyze_segments(text).map(|list| json!(list))
                        } else {
                            client.analyze(text).map(|result| json!(result))
                        }
                    } else if by_segment {
                        client
                            .analyze_segments_with(text, call())
                            .map(|list| json!(list))
                    } else {
                        client
                            .analyze_with(text, call())
                            .map(|result| json!(result))
                    }
                }
            }
        }
    };
    // No key the case uses may appear in an error.
    let mut secrets = vec![api_key.to_string()];

    secrets.extend(options["publishableKey"].as_str().map(str::to_string));
    secrets.extend(keys.clone().unwrap_or_default());

    // The outcome.
    match (&outcome, &expect["error"]) {
        (Ok(actual), Value::Null) => {
            let expected = &expect[match method {
                "createPublishableKey" => "publishableKey",
                "analyzeSegments" => "results",
                "submit" => "submission",
                "submitLarge" => "submissions",
                "getResult" | "waitForResult" => "asyncResult",
                _ => "result",
            }];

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
            if secrets.iter().any(|secret| leaks(error, secret)) {
                problems.push("the error's string form holds a key".to_string());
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
    if let Some(wanted) = expect["keyFetches"].as_u64() {
        let fetched = key_fetches.load(Ordering::SeqCst) as u64;

        if fetched != wanted {
            problems.push(format!("{fetched} key fetches, expected {wanted}"));
        }
    }
    if let Some(wanted) = expect["authorizations"].as_array() {
        let sent: Vec<Value> = requests
            .iter()
            .map(|request| request["headers"]["authorization"].clone())
            .collect();

        if &sent != wanted {
            problems.push(format!("authorizations {sent:?}, expected {wanted:?}"));
        }
    }
    // Device proofs: one the server found valid on every request, all from this device key
    // and each with an id of its own; or no DPoP header at all.
    match (expect["deviceProofs"].as_u64(), &device_key) {
        (Some(wanted), Some(device_key)) => {
            let mut ids = std::collections::HashSet::new();

            if requests.len() as u64 != wanted {
                problems.push(format!(
                    "{} requests, expected {wanted} with proofs",
                    requests.len()
                ));
            }
            for (index, request) in requests.iter().enumerate() {
                let proof = &request["deviceProof"];

                if proof["valid"] != true || proof["thumbprint"] != device_key.thumbprint() {
                    problems.push(format!("request {index}: device proof {proof}"));
                }
                ids.insert(proof["jti"].to_string());
            }
            if ids.len() != requests.len() {
                problems.push("two device proofs share a jti".to_string());
            }
        }
        _ => {
            if requests
                .iter()
                .any(|request| !request["headers"]["dpop"].is_null())
            {
                problems.push("a DPoP header was sent without a device key".to_string());
            }
        }
    }
    let mut sent = Vec::new();
    let mut models = Vec::new();
    // The model in force: the call's, else the client's, else none.
    let in_force = match &case["call"]["model"] {
        Value::Null => &options["model"],
        model => model,
    };
    // A result is fetched with a GET for its id, as one segment of the path.
    let (verb, path) = if fetching {
        let path = match expect["request"]["path"].as_str() {
            Some(path) => path.to_string(),
            None => format!("/v1/results/{id}"),
        };

        ("GET", path)
    } else if minting {
        ("POST", "/v1/publishable-keys".to_string())
    } else {
        ("POST", "/v1/analyze".to_string())
    };

    for (field, sent) in [("method", verb), ("path", path.as_str())] {
        if expect["request"]
            .get(field)
            .is_some_and(|wanted| wanted != sent)
        {
            problems.push(format!(
                "the case expects {field} {}, the runner {sent}",
                expect["request"][field]
            ));
        }
    }

    for (index, request) in requests.iter().enumerate() {
        let headers = &request["headers"];
        let body: Option<Value> = request["body"]
            .as_str()
            .and_then(|body| serde_json::from_str(body).ok());
        let agent = headers["user-agent"].as_str().unwrap_or_default();

        if request["method"] != verb || request["path"] != path.as_str() {
            problems.push(format!(
                "request {index}: {} {}",
                request["method"], request["path"]
            ));
        }
        if !user_agent.is_match(agent) {
            problems.push(format!("request {index}: user-agent {agent:?}"));
        }
        if fetching {
            // With the key, and nothing in a body: so no content type either.
            if request["body"]
                .as_str()
                .is_some_and(|body| !body.is_empty())
            {
                problems.push(format!("request {index}: a GET with a body"));
            }
            if !headers["content-type"].is_null() {
                problems.push(format!(
                    "request {index}: a GET with content-type {}",
                    headers["content-type"]
                ));
            }
            if headers["authorization"].is_null() {
                problems.push(format!("request {index}: a GET without the key"));
            }
            continue;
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
        if minting {
            // The body is exactly the params given, under the API's names.
            let wanted = expect["request"].get("body").cloned().unwrap_or(json!({}));

            if !body.as_ref().is_some_and(|body| same(body, &wanted)) {
                problems.push(format!("request {index}: body {}", request["body"]));
            }
            continue;
        }
        if index == 0 && !minting {
            if let Some(wanted) = expect["request"].get("body") {
                if !body.as_ref().is_some_and(|body| same(body, wanted)) {
                    problems.push(format!("request {index}: body {}", request["body"]));
                }
            }
        }
        // The body is exactly {text}, or exactly {text, model} when it names a model: the
        // case's text, or with `segments` one piece of it. An environment is sent by submit,
        // the one the call named, and by nothing else.
        match body.as_ref().and_then(Value::as_object) {
            Some(body)
                if body.len()
                    == 1 + usize::from(body.contains_key("model")) + usize::from(submitting)
                    && body.get("model").is_none_or(Value::is_string)
                    && (!submitting || body.get("environment") == Some(&json!(environment)))
                    && body
                        .get("text")
                        .and_then(Value::as_str)
                        .is_some_and(|sent| !expect["segments"].is_null() || sent == text) =>
            {
                sent.push(body["text"].as_str().unwrap().to_string());
                models.push(body.get("model").cloned().unwrap_or(Value::Null));
            }
            _ => problems.push(format!("request {index}: body {}", request["body"])),
        }
    }
    if !minting {
        // Each request's model as listed, or else the one in force for every request.
        let wanted = match expect["models"].as_array() {
            Some(listed) => listed.clone(),
            None => vec![in_force.clone(); models.len()],
        };

        if models != wanted {
            problems.push(format!("models {models:?}, expected {wanted:?}"));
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

/// A device key made the way an app would make one: the public key's two coordinates, and a
/// function that signs with the private key and answers r then s.
fn device_key() -> DeviceKey {
    let signing = SigningKey::from_slice(&[0x5a; 32]).unwrap();
    let public = signing.verifying_key().to_encoded_point(false);

    DeviceKey::from_sec1_bytes(public.as_bytes(), move |message| {
        let signature: Signature = signing.sign(message);

        Ok::<[u8; 64], Infallible>(signature.to_bytes().into())
    })
    .unwrap()
}

/// A fetched result as the cases state one: {id, status}, with the result when completed and
/// the error when failed.
fn fetched(result: AsyncResult) -> Value {
    let mut stated = json!({ "id": result.id(), "status": result.status() });

    match result {
        AsyncResult::Pending { .. } => {}
        AsyncResult::Completed { result, .. } => stated["result"] = json!(result),
        AsyncResult::Failed { error, .. } => stated["error"] = json!(error),
    }

    stated
}

/// A minted key as the cases state one.
fn minted(key: PublishableKey) -> Value {
    json!({
        "id": key.id,
        "key": key.key,
        "expiresAt": key.expires_at,
        "allowedOrigins": key.allowed_origins,
        "deviceKey": key.device_key,
        "maxUnits": key.max_units,
        "label": key.label,
    })
}

/// The case's class name for a variant.
fn class_of(error: &Error) -> &'static str {
    match error {
        Error::InvalidRequest(_) => "InvalidRequestError",
        Error::Authentication(_) => "AuthenticationError",
        Error::PermissionDenied(_) => "PermissionDeniedError",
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

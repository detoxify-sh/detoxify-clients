//! What needs no request, checked against every vector in conformance/webhooks.json: the id
//! a text's result has, and whether a webhook delivery is genuine. That file's `$comment` is
//! the specification.

use std::collections::{BTreeMap, HashMap};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use detoxify_sh::{
    AnalyzeResult, Error, ResultError, WebhookEvent, WebhookOptions, result_id, verify_webhook,
    verify_webhook_with,
};
use serde_json::Value;

fn vectors() -> Value {
    let file = concat!(env!("CARGO_MANIFEST_DIR"), "/../conformance/webhooks.json");

    serde_json::from_str(&std::fs::read_to_string(file).unwrap()).unwrap()
}

fn at(seconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(seconds)
}

/// A vector's headers, as pairs.
fn headers_of(vector: &Value) -> Vec<(String, String)> {
    vector["headers"]
        .as_object()
        .unwrap()
        .iter()
        .map(|(name, value)| (name.clone(), value.as_str().unwrap().to_string()))
        .collect()
}

/// The time and the tolerance a vector is checked with.
fn options_of(vector: &Value) -> WebhookOptions {
    let options = WebhookOptions::new().now(at(vector["now"].as_u64().unwrap()));

    match vector["toleranceSeconds"].as_u64() {
        Some(seconds) => options.tolerance(Duration::from_secs(seconds)),
        None => options,
    }
}

/// A vector's delivery, checked as the vector says to.
fn check(vector: &Value) -> Result<WebhookEvent, Box<Error>> {
    verify_webhook_with(
        vector["secret"].as_str().unwrap(),
        headers_of(vector),
        vector["body"].as_str().unwrap(),
        options_of(vector),
    )
    .map_err(Box::new)
}

/// Whether an event is the one a vector states: {id, type, created, environment, resultId},
/// with result and error only when it has them.
fn assert_event(event: &WebhookEvent, stated: &Value, name: &str) {
    let text = |field: &str| stated[field].as_str().unwrap();
    let result: Option<AnalyzeResult> = stated
        .get("result")
        .map(|result| serde_json::from_value(result.clone()).unwrap());
    let error: Option<ResultError> = stated
        .get("error")
        .map(|error| serde_json::from_value(error.clone()).unwrap());

    assert_eq!(event.id, text("id"), "{name}");
    assert_eq!(event.event_type, text("type"), "{name}");
    assert_eq!(event.created, text("created"), "{name}");
    assert_eq!(event.environment, text("environment"), "{name}");
    assert_eq!(event.result_id, text("resultId"), "{name}");
    assert_eq!(event.result, result, "{name}");
    assert_eq!(event.error, error, "{name}");
}

#[test]
fn a_results_id_is_the_one_every_vector_states() {
    let suite = vectors();
    let ids = suite["resultIds"].as_array().unwrap();

    assert!(!ids.is_empty());
    for vector in ids {
        assert_eq!(
            result_id(vector["text"].as_str().unwrap(), vector["model"].as_str()),
            vector["id"].as_str().unwrap(),
            "{}",
            vector["name"]
        );
    }
}

#[test]
fn every_delivery_among_the_vectors_is_accepted_or_refused_as_stated() {
    let suite = vectors();
    let verifications = suite["verifications"].as_array().unwrap();
    let (mut accepted, mut refused) = (0, 0);

    for vector in verifications {
        let name = vector["name"].as_str().unwrap();
        let secret = vector["secret"].as_str().unwrap();

        match (check(vector), vector["valid"].as_bool().unwrap()) {
            (Ok(event), true) => {
                assert_event(&event, &vector["event"], name);
                accepted += 1;
            }
            (Err(error), false) => {
                // The base error, with the code and no status.
                assert!(matches!(*error, Error::Api(_)), "{name}: {error:?}");
                assert_eq!(
                    (error.code(), error.status()),
                    (Some("invalid_webhook"), None),
                    "{name}"
                );
                // Nothing an attacker could use, or a log should not hold: not the secret, and
                // no signature at all.
                for form in [
                    error.message().to_string(),
                    error.to_string(),
                    format!("{error:?}"),
                ] {
                    assert!(!form.contains(secret), "{name}: {form}");
                    assert!(!form.contains("v1="), "{name}: {form}");
                }
                refused += 1;
            }
            (Ok(event), false) => panic!("{name}: accepted as {event:?}"),
            (Err(error), true) => panic!("{name}: refused with {error}"),
        }
    }
    assert!(accepted > 0 && refused > 0);
}

#[test]
fn each_refusal_says_which_check_failed() {
    let suite = vectors();
    let said = |name: &str| {
        let vector = suite["verifications"]
            .as_array()
            .unwrap()
            .iter()
            .find(|vector| vector["name"] == name)
            .unwrap_or_else(|| panic!("no vector named {name}"));

        check(vector).unwrap_err().message().to_string()
    };

    assert!(said("no id").contains("header is missing"));
    assert!(said("a timestamp with a sign").contains("not a whole number"));
    assert!(said("too old").contains("too far from now"));
    assert!(said("a signature of another version only").contains("no v1 signature"));
    assert!(said("the body changed").contains("does not match"));
    assert!(said("genuine, and a JSON array").contains("not an event"));
}

#[test]
fn a_delivery_is_checked_whichever_way_the_body_and_the_headers_are_held() {
    let suite = vectors();
    let vector = &suite["verifications"][0];
    let secret = vector["secret"].as_str().unwrap();
    let body = vector["body"].as_str().unwrap();
    let pairs = headers_of(vector);
    let options = || options_of(vector);
    let genuine = |outcome: Result<WebhookEvent, Error>| {
        assert_event(&outcome.unwrap(), &vector["event"], "the first vector");
    };

    // The body as bytes, as a server that has not decoded it holds it, borrowed or owned.
    genuine(verify_webhook_with(
        secret,
        pairs.clone(),
        body.as_bytes(),
        options(),
    ));
    let (bytes, string): (Vec<u8>, String) = (body.into(), body.into());

    genuine(verify_webhook_with(secret, pairs.clone(), bytes, options()));
    genuine(verify_webhook_with(
        secret,
        pairs.clone(),
        string,
        options(),
    ));
    // Headers in a map, by reference, and as borrowed pairs.
    let hashed: HashMap<String, String> = pairs.iter().cloned().collect();
    let sorted: BTreeMap<&str, &str> = pairs
        .iter()
        .map(|(name, value)| (name.as_str(), value.as_str()))
        .collect();

    genuine(verify_webhook_with(secret, &hashed, body, options()));
    genuine(verify_webhook_with(secret, sorted, body, options()));
    genuine(verify_webhook_with(
        secret,
        pairs
            .iter()
            .map(|(name, value)| (name.as_str(), value.as_bytes())),
        body,
        options(),
    ));
    // As `http::HeaderMap` holds them, which is what axum, hyper and reqwest hand over; with a
    // header sent twice, of which the first counts, and others beside them.
    let mut held = reqwest::header::HeaderMap::new();

    held.insert("content-type", "application/json".parse().unwrap());
    for (name, value) in &pairs {
        let name: reqwest::header::HeaderName = name.parse().unwrap();

        held.append(name.clone(), value.parse().unwrap());
        held.append(name, "v1=another".parse().unwrap());
    }
    genuine(verify_webhook_with(secret, &held, body, options()));
}

#[test]
fn the_clock_is_used_when_the_time_is_not_given_so_an_old_delivery_is_refused() {
    let suite = vectors();
    let vector = &suite["verifications"][0];
    let secret = vector["secret"].as_str().unwrap();
    let body = vector["body"].as_str().unwrap();
    let sent: u64 = vector["headers"]["webhook-timestamp"]
        .as_str()
        .unwrap()
        .parse()
        .unwrap();
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let apart = now.abs_diff(sent);
    let outcome = verify_webhook(secret, headers_of(vector), body);

    // The vector's delivery is from one fixed moment, so it is too old (or too new) on any
    // day but that one.
    if apart > 300 {
        let error = outcome.unwrap_err();

        assert_eq!(error.code(), Some("invalid_webhook"));
        assert!(error.message().contains("too far from now"), "{error}");
    } else {
        outcome.unwrap();
    }
    // And it is the clock's distance that counts: a tolerance that reaches it accepts it,
    // and one a little short of it does not.
    let genuine_within = |seconds| {
        verify_webhook_with(
            secret,
            headers_of(vector),
            body,
            WebhookOptions::new().tolerance(Duration::from_secs(seconds)),
        )
        .is_ok()
    };

    assert!(genuine_within(apart + 60));
    if apart > 120 {
        assert!(!genuine_within(apart - 60));
    }
}

#[test]
fn nothing_is_checked_without_a_secret() {
    let suite = vectors();
    let vector = &suite["verifications"][0];
    let error = verify_webhook_with(
        "",
        headers_of(vector),
        vector["body"].as_str().unwrap(),
        options_of(vector),
    )
    .unwrap_err();

    assert_eq!(
        (error.code(), error.status()),
        (Some("invalid_configuration"), None)
    );
}

#[test]
fn a_timestamp_too_long_to_be_a_number_is_too_far_from_now() {
    let headers = [
        ("webhook-id", "dlv_1"),
        ("webhook-timestamp", "99999999999999999999999999"),
        ("webhook-signature", "v1=00"),
    ];
    let error = verify_webhook("whsec_test", headers, "{}").unwrap_err();

    assert_eq!(error.code(), Some("invalid_webhook"));
    assert!(error.message().contains("too far from now"), "{error}");
}

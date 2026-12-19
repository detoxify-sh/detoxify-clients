//! What an asynchronous call needs that is not a request: the id a text's result has, and
//! checking that a webhook delivery is genuine. Neither needs a client, a key or a mode, so
//! both are plain functions.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::Value;

use crate::device::sha256;
use crate::results::{ResultError, read_error, read_result};
use crate::{AnalyzeResult, Error, ORIGINAL_MODEL};

/// How far a delivery's timestamp may be from now unless told otherwise.
pub const DEFAULT_WEBHOOK_TOLERANCE: Duration = Duration::from_secs(300);

/// The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
/// here and not left to `char::is_whitespace` or `str::trim`, which take a different set
/// (U+0085 is whitespace to them and U+FEFF is not), so that it is the same list every client
/// carries.
const WHITESPACE: [char; 25] = [
    '\u{9}', '\u{A}', '\u{B}', '\u{C}', '\u{D}', '\u{20}', '\u{A0}', '\u{1680}', '\u{2000}',
    '\u{2001}', '\u{2002}', '\u{2003}', '\u{2004}', '\u{2005}', '\u{2006}', '\u{2007}', '\u{2008}',
    '\u{2009}', '\u{200A}', '\u{2028}', '\u{2029}', '\u{202F}', '\u{205F}', '\u{3000}', '\u{FEFF}',
];

/// What a delivery says happened: a result is ready, or the call could not be scored.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct WebhookEvent {
    /// This delivery's id, the same on every retry: drop one you have already handled.
    pub id: String,
    /// The event's `type`: `analysis.completed` or `analysis.failed`; or a type newer than
    /// this client, as sent.
    pub event_type: String,
    /// When the result was ready, ISO 8601.
    pub created: String,
    /// The environment the call named.
    pub environment: String,
    /// The id the call was answered with ([`Submission::id`](crate::Submission)).
    pub result_id: String,
    /// The scores, on `analysis.completed`: what `analyze` would have answered.
    pub result: Option<AnalyzeResult>,
    /// Why, on `analysis.failed`.
    pub error: Option<ResultError>,
}

/// What one call of [`verify_webhook_with`] may say for itself.
///
/// ```
/// use std::time::Duration;
/// use detoxify_sh::WebhookOptions;
///
/// let options = WebhookOptions::new().tolerance(Duration::from_secs(60));
/// ```
#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[non_exhaustive]
pub struct WebhookOptions {
    /// How far the delivery's timestamp may be from now, in whole seconds. `None` is
    /// [`DEFAULT_WEBHOOK_TOLERANCE`], five minutes.
    pub tolerance: Option<Duration>,
    /// The present time. For tests; `None` is the clock.
    pub now: Option<SystemTime>,
}

impl WebhookOptions {
    /// Nothing said: the check is as [`verify_webhook`] makes it.
    pub fn new() -> Self {
        Self::default()
    }

    /// How far the delivery's timestamp may be from now, in whole seconds.
    #[must_use]
    pub fn tolerance(mut self, tolerance: Duration) -> Self {
        self.tolerance = Some(tolerance);
        self
    }

    /// The present time, in place of the clock's. For tests.
    #[must_use]
    pub fn now(mut self, now: SystemTime) -> Self {
        self.now = Some(now);
        self
    }
}

/// A text as the API cleans it before it measures, scores or names it: no whitespace at
/// either end, and each run of whitespace inside as one space.
fn cleaned(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut pending = false;

    for character in text.chars() {
        if WHITESPACE.contains(&character) {
            pending = !out.is_empty();
        } else {
            if pending {
                out.push(' ');
            }
            out.push(character);
            pending = false;
        }
    }

    out
}

fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write as _;

    let mut out = String::with_capacity(bytes.len() * 2);

    for byte in bytes {
        // Writing to a `String` cannot fail.
        let _ = write!(out, "{byte:02x}");
    }

    out
}

/// The id the result of scoring `text` with `model` has: what `submit` answers with for
/// them, computed here without a request. With it you can tell which text a webhook's
/// delivery is about without keeping the ids you were given.
///
/// It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API
/// cleans it. No model named is the default model (`original`).
///
/// ```
/// use detoxify_sh::result_id;
///
/// assert_eq!(
///     result_id("  You are a\twonderful person\n", None),
///     result_id("You are a wonderful person", Some("original")),
/// );
/// ```
pub fn result_id(text: &str, model: Option<&str>) -> String {
    let mut named = model.unwrap_or(ORIGINAL_MODEL).as_bytes().to_vec();

    named.push(0);
    named.extend_from_slice(cleaned(text).as_bytes());

    hex(&sha256(&named))
}

/// HMAC-SHA256 (RFC 2104) of the parts of a message, one after another. Here, on the crate's
/// own SHA-256, because one signature for each delivery is not worth a dependency.
fn hmac_sha256(key: &[u8], parts: &[&[u8]]) -> [u8; 32] {
    const BLOCK: usize = 64;
    // A key longer than a block is used as its hash; a shorter one is filled with zeros.
    let mut block = [0u8; BLOCK];

    if key.len() > BLOCK {
        block[..32].copy_from_slice(&sha256(key));
    } else {
        block[..key.len()].copy_from_slice(key);
    }
    let mut inner: Vec<u8> = block.iter().map(|byte| byte ^ 0x36).collect();

    for part in parts {
        inner.extend_from_slice(part);
    }
    let mut outer: Vec<u8> = block.iter().map(|byte| byte ^ 0x5c).collect();

    outer.extend_from_slice(&sha256(&inner));

    sha256(&outer)
}

/// The signature a genuine delivery carries: `v1=` and the HMAC, in hex, of the id, a full
/// stop, the timestamp as it was sent, a full stop, and the body's bytes.
fn signature_of(secret: &str, id: &[u8], timestamp: &[u8], body: &[u8]) -> String {
    let mac = hmac_sha256(secret.as_bytes(), &[id, b".", timestamp, b".", body]);

    format!("v1={}", hex(&mac))
}

/// Whether `entry` is `expected`, in a time that says nothing of where they differ: every
/// byte of `expected` is compared, whatever was found before it.
fn same_signature(entry: &[u8], expected: &[u8]) -> bool {
    let mut difference = entry.len() ^ expected.len();

    for (index, &byte) in expected.iter().enumerate() {
        difference |= usize::from(byte ^ entry.get(index).copied().unwrap_or(0));
    }

    difference == 0
}

/// Checks that a request to your webhook came from us, and returns what it says.
///
/// `secret` is the webhook's secret (`whsec_…`), as the console showed it. `headers` are the
/// request's, as pairs of name and value: an `http::HeaderMap` by reference (what axum, hyper
/// and reqwest hold), a map or a list of strings. `body` is the request's body exactly as it
/// arrived, before any JSON parsing, as bytes or a string: a body parsed and written out
/// again is not the body that was signed.
///
/// Returns an [`Error::Api`] of code `invalid_webhook` if the signature is not ours, the
/// delivery is older than five minutes (someone sending an old one again), or the body is
/// not an event. Answer those with a 400, and anything this returns in `Ok` with a 2xx.
///
/// ```
/// use detoxify_sh::verify_webhook;
///
/// let headers = [
///     ("webhook-id", "dlv_1"),
///     ("webhook-timestamp", "1798804800"),
///     ("webhook-signature", "v1=0000"),
/// ];
/// let error = verify_webhook("whsec_…", headers, b"{}").unwrap_err();
///
/// assert_eq!(error.code(), Some("invalid_webhook"));
/// ```
pub fn verify_webhook<H, N, V>(
    secret: &str,
    headers: H,
    body: impl AsRef<[u8]>,
) -> Result<WebhookEvent, Error>
where
    H: IntoIterator<Item = (N, V)>,
    N: AsRef<str>,
    V: AsRef<[u8]>,
{
    verify_webhook_with(secret, headers, body, WebhookOptions::new())
}

/// [`verify_webhook`] with what this one check says for itself: how far the delivery's
/// timestamp may be from now, and (for tests) what now is.
pub fn verify_webhook_with<H, N, V>(
    secret: &str,
    headers: H,
    body: impl AsRef<[u8]>,
    options: WebhookOptions,
) -> Result<WebhookEvent, Error>
where
    H: IntoIterator<Item = (N, V)>,
    N: AsRef<str>,
    V: AsRef<[u8]>,
{
    if secret.is_empty() {
        return Err(Error::configuration(
            "verify_webhook needs the webhook's secret (whsec_…).",
        ));
    }
    // The three headers, whatever the case of their names; the first of each when one is
    // sent twice.
    let (mut id, mut timestamp, mut signature) = (None, None, None);

    for (name, value) in headers {
        let name = name.as_ref();
        let held = if name.eq_ignore_ascii_case("webhook-id") {
            &mut id
        } else if name.eq_ignore_ascii_case("webhook-timestamp") {
            &mut timestamp
        } else if name.eq_ignore_ascii_case("webhook-signature") {
            &mut signature
        } else {
            continue;
        };

        if held.is_none() {
            *held = Some(value.as_ref().to_vec());
        }
    }
    let (Some(id), Some(timestamp), Some(signature)) = (id, timestamp, signature) else {
        return Err(Error::webhook(
            "a webhook-id, webhook-timestamp or webhook-signature header is missing",
        ));
    };

    if timestamp.is_empty() || !timestamp.iter().all(u8::is_ascii_digit) {
        return Err(Error::webhook("its timestamp is not a whole number"));
    }
    let now = options
        .now
        .unwrap_or_else(SystemTime::now)
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_secs());
    let tolerance = options
        .tolerance
        .unwrap_or(DEFAULT_WEBHOOK_TOLERANCE)
        .as_secs();
    // Digits too many for a number are a time further off than any tolerance.
    let sent: Option<u64> = std::str::from_utf8(&timestamp)
        .ok()
        .and_then(|digits| digits.parse().ok());

    if sent.is_none_or(|sent| now.abs_diff(sent) > tolerance) {
        return Err(Error::webhook("its timestamp is too far from now"));
    }
    let body = body.as_ref();
    let expected = signature_of(secret, &id, &timestamp, body);
    let (mut genuine, mut versioned) = (false, false);

    // Every entry is compared, and each in full whatever differs, so the time taken says
    // nothing of which entry matched or where one differed.
    for entry in signature.split(|&byte| byte == b' ') {
        if entry.starts_with(b"v1=") {
            versioned = true;
            genuine |= same_signature(entry, expected.as_bytes());
        }
    }
    if !versioned {
        return Err(Error::webhook("its signature header has no v1 signature"));
    }
    if !genuine {
        return Err(Error::webhook("its signature does not match"));
    }

    // Only now is the body read: nothing is parsed that we did not sign.
    serde_json::from_slice(body)
        .ok()
        .and_then(read_event)
        .ok_or_else(|| Error::webhook("its body is not an event"))
}

/// A delivery's body as its event; `None` unless it is a JSON object with strings `id`,
/// `type`, `created`, `environment` and `result_id`.
fn read_event(json: Value) -> Option<WebhookEvent> {
    let Value::Object(mut body) = json else {
        return None;
    };
    let text = |body: &serde_json::Map<String, Value>, field: &str| {
        body.get(field).and_then(Value::as_str).map(str::to_string)
    };

    Some(WebhookEvent {
        id: text(&body, "id")?,
        event_type: text(&body, "type")?,
        created: text(&body, "created")?,
        environment: text(&body, "environment")?,
        result_id: text(&body, "result_id")?,
        result: read_result(body.remove("result")),
        error: read_error(body.remove("error")),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// RFC 4231's test cases for HMAC-SHA256: a short key, a key shorter than the hash, a
    /// key of 0xaa, and (cases 6 and 7) keys longer than a block, which are hashed first.
    #[test]
    fn hmac_sha256_agrees_with_rfc_4231() {
        let long_key = [0xaa; 131];
        let cases: [(&[u8], &[u8], &str); 5] = [
            (
                &[0x0b; 20],
                b"Hi There",
                "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7",
            ),
            (
                b"Jefe",
                b"what do ya want for nothing?",
                "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
            ),
            (
                &[0xaa; 20],
                &[0xdd; 50],
                "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe",
            ),
            (
                &long_key,
                b"Test Using Larger Than Block-Size Key - Hash Key First",
                "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
            ),
            (
                &long_key,
                b"This is a test using a larger than block-size key and a larger than \
                  block-size data. The key needs to be hashed before being used by the HMAC \
                  algorithm.",
                "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2",
            ),
        ];

        for (key, message, mac) in cases {
            assert_eq!(hex(&hmac_sha256(key, &[message])), mac);
            // In parts, it is the same message.
            let (start, end) = message.split_at(message.len() / 2);

            assert_eq!(hex(&hmac_sha256(key, &[start, b"", end])), mac);
        }
    }

    /// The specification's vectors, or `None` in the package, which holds no specification.
    fn vectors() -> Option<Value> {
        let file = concat!(env!("CARGO_MANIFEST_DIR"), "/../conformance/webhooks.json");

        std::fs::read_to_string(file)
            .ok()
            .map(|text| serde_json::from_str(&text).unwrap())
    }

    #[test]
    fn a_delivery_is_signed_as_the_specifications_vectors_are() {
        let Some(suite) = vectors() else { return };
        let signatures = suite["signatures"].as_array().unwrap();

        assert!(!signatures.is_empty());
        for vector in signatures {
            let timestamp = match &vector["timestamp"] {
                Value::String(sent) => sent.clone(),
                number => number.to_string(),
            };
            let signed = signature_of(
                vector["secret"].as_str().unwrap(),
                vector["id"].as_str().unwrap().as_bytes(),
                timestamp.as_bytes(),
                vector["body"].as_str().unwrap().as_bytes(),
            );

            assert_eq!(signed, vector["signature"].as_str().unwrap(), "{vector}");
        }
    }

    #[test]
    fn signatures_are_compared_whole() {
        let expected = b"v1=abcdef";

        assert!(same_signature(b"v1=abcdef", expected));
        for other in [
            &b"v1=abcdeg"[..],
            b"v1=abcde",
            b"v1=abcdef0",
            b"V1=abcdef",
            b"v1=",
            b"",
        ] {
            assert!(!same_signature(other, expected), "{other:?}");
        }
    }

    #[test]
    fn the_whitespace_listed_is_the_specifications_and_not_rusts() {
        let Some(suite) = vectors() else { return };
        let listed: Vec<char> = suite["whitespace"]
            .as_array()
            .unwrap()
            .iter()
            .map(|point| char::from_u32(point.as_u64().unwrap() as u32).unwrap())
            .collect();

        assert_eq!(listed, WHITESPACE);
        // Why the list is not left to the language: the two disagree.
        assert!('\u{85}'.is_whitespace() && !WHITESPACE.contains(&'\u{85}'));
        assert!(!'\u{FEFF}'.is_whitespace() && WHITESPACE.contains(&'\u{FEFF}'));
    }

    #[test]
    fn a_text_is_cleaned_at_its_ends_and_each_run_inside_is_one_space() {
        assert_eq!(cleaned("  a \t\n b\u{3000}c  "), "a b c");
        assert_eq!(cleaned("\u{FEFF}a\u{FEFF}"), "a");
        assert_eq!(cleaned(" \u{2028} "), "");
        assert_eq!(cleaned("a\u{85}b\u{200B}c"), "a\u{85}b\u{200B}c");
    }
}

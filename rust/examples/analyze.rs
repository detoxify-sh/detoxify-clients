//! Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and
//! code. DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
//!
//! `cargo run -q --example analyze`

use detoxify_sh::{Detoxify, Error};
use serde_json::json;

#[tokio::main]
async fn main() {
    let mut builder = Detoxify::builder();

    if let Some(url) = std::env::var("DETOXIFY_BASE_URL")
        .ok()
        .filter(|url| !url.is_empty())
    {
        builder = builder.base_url(url);
    }
    let detoxify = builder.build().expect("a usable configuration");
    let text = std::env::var("DETOXIFY_TEXT").unwrap_or_else(|_| "hello".to_string());

    let line = match detoxify.analyze(&text).await {
        Ok(result) => json!({ "ok": true, "model": result.model, "scores": result.scores }),
        // The class is the name every client's example prints for this kind of error.
        Err(error) => json!({
            "ok": false,
            "class": class_of(&error),
            "code": error.code(),
            "status": error.status(),
        }),
    };

    println!("{line}");
}

fn class_of(error: &Error) -> &'static str {
    match error {
        Error::InvalidRequest(_) => "InvalidRequestError",
        Error::Authentication(_) => "AuthenticationError",
        Error::QuotaExceeded(_) => "QuotaExceededError",
        Error::AccountSuspended(_) => "AccountSuspendedError",
        Error::RateLimit(_) => "RateLimitError",
        Error::ServiceUnavailable(_) => "ServiceUnavailableError",
        Error::Network(_) => "NetworkError",
        _ => "DetoxifyError",
    }
}

//! Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and
//! code. DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
//! With DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs
//! a paid plan) and the result waited for, in place of a call that waits.
//!
//! `cargo run -q --example analyze`

use detoxify_sh::{AsyncResult, Detoxify, Error};
use serde_json::{Value, json};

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

    let environment = std::env::var("DETOXIFY_EXAMPLE_ENVIRONMENT")
        .ok()
        .filter(|environment| !environment.is_empty());
    // An async block and not a function of its own: the two ways share the one line printed.
    let outcome: Result<Value, Error> = async {
        let Some(environment) = environment else {
            let result = detoxify.analyze(&text).await?;

            return Ok(json!({ "ok": true, "model": result.model, "scores": result.scores }));
        };
        // Handed over to be scored later, and its result waited for.
        let id = detoxify.submit(&text, &environment).await?.id;

        Ok(match detoxify.wait_for_result(&id).await? {
            AsyncResult::Completed { result, .. } => {
                json!({ "ok": true, "id": id, "model": result.model, "scores": result.scores })
            }
            AsyncResult::Failed { error, .. } => json!({
                "ok": false,
                "id": id,
                "class": "DetoxifyError",
                "code": error.code,
                "status": null,
            }),
            // Waiting returns no result that is still pending: it gives up with an error.
            AsyncResult::Pending { .. } => unreachable!("a result waited for is not pending"),
        })
    }
    .await;
    let line = outcome.unwrap_or_else(|error| {
        // The class is the name every client's example prints for this kind of error.
        json!({
            "ok": false,
            "class": class_of(&error),
            "code": error.code(),
            "status": error.status(),
        })
    });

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

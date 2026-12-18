//! The Rust client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text,
//! from one call.
//!
//! ```no_run
//! use detoxify_sh::Detoxify;
//!
//! # async fn run() -> Result<(), detoxify_sh::Error> {
//! let detoxify = Detoxify::from_env(); // reads DETOXIFY_API_KEY
//! let result = detoxify.analyze("You are a wonderful person").await?;
//!
//! if result.scores.toxicity > 0.8 {
//!     // hold the comment for review
//! }
//! # Ok(())
//! # }
//! ```
//!
//! That is for your server, which holds the API key. An app on someone's device never gets
//! the API key: the server mints a short-lived publishable key
//! ([`Detoxify::create_publishable_key`]) and the app uses it in [`Mode::Client`].
//!
//! [`Detoxify`] is async and runs on Tokio. With the `blocking` feature,
//! `detoxify_sh::blocking::Detoxify` does the same on the calling thread.
#![forbid(unsafe_code)]
#![warn(missing_docs)]
#![cfg_attr(docsrs, feature(doc_cfg))]

#[cfg(feature = "blocking")]
#[cfg_attr(docsrs, doc(cfg(feature = "blocking")))]
pub mod blocking;
pub mod cache;
mod client;
mod config;
mod device;
mod error;
mod keys;
mod lru;
mod segments;
mod store;

use serde::{Deserialize, Serialize};

pub use client::Detoxify;
pub use config::{
    BuildError, Builder, CacheOptions, DEFAULT_BASE_URL, DEFAULT_MAX_RETRIES, DEFAULT_TIMEOUT,
};
pub use device::DeviceKey;
pub use error::{ApiError, BoxError, CallbackError, Error, ErrorDetail, NetworkError};
pub use keys::{Mode, PublishableKey, PublishableKeyParams};
pub use segments::{MAX_TEXT_LENGTH, MAX_TEXT_LENGTHS};
pub use store::{
    Cache, CacheFuture, CacheOperation, CacheStore, DEFAULT_CACHE_TIMEOUT, cache_key,
    model_cache_key,
};

/// This client's version.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// The model whose answer always has every score, and the API's default.
const ORIGINAL_MODEL: &str = "original";

/// What the API found in a text.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct AnalyzeResult {
    /// The model that produced the scores.
    pub model: String,
    /// The scores.
    pub scores: Scores,
}

impl<'de> Deserialize<'de> for AnalyzeResult {
    /// The API's answer, checked: the default model must have its six scores, as it always
    /// had. Any other must have `toxicity`. Either has whichever of the rest it sent as
    /// numbers.
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Answer {
            model: String,
            scores: Scores,
        }
        let Answer { model, scores } = Answer::deserialize(deserializer)?;
        let Scores {
            toxicity: _,
            severe_toxicity,
            obscene,
            threat,
            insult,
            identity_attack,
            // Another model's: never asked of the default.
            sexual_explicit: _,
        } = scores;
        let all = [severe_toxicity, obscene, threat, insult, identity_attack]
            .iter()
            .all(Option::is_some);

        if model == ORIGINAL_MODEL && !all {
            return Err(serde::de::Error::custom(
                "the default model's answer lacks a score",
            ));
        }

        Ok(Self { model, scores })
    }
}

/// An answer's score when it is a number, and `None` when it is anything else: a model that
/// does not return a score may leave it out or say so in some other way.
fn number_or_absent<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<f64>, D::Error> {
    serde_json::Value::deserialize(deserializer).map(|value| value.as_f64())
}

/// Probabilities from 0 to 1 that the text is each of these. Your application chooses the
/// thresholds.
///
/// Which there are depends on the model. The default model (`original`) has the first six,
/// `unbiased` has all seven, and another may have only `toxicity`, and then the rest are
/// `None`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Scores {
    #[allow(missing_docs)]
    pub toxicity: f64,
    #[allow(missing_docs)]
    #[serde(
        default,
        deserialize_with = "number_or_absent",
        skip_serializing_if = "Option::is_none"
    )]
    pub severe_toxicity: Option<f64>,
    #[allow(missing_docs)]
    #[serde(
        default,
        deserialize_with = "number_or_absent",
        skip_serializing_if = "Option::is_none"
    )]
    pub obscene: Option<f64>,
    #[allow(missing_docs)]
    #[serde(
        default,
        deserialize_with = "number_or_absent",
        skip_serializing_if = "Option::is_none"
    )]
    pub threat: Option<f64>,
    #[allow(missing_docs)]
    #[serde(
        default,
        deserialize_with = "number_or_absent",
        skip_serializing_if = "Option::is_none"
    )]
    pub insult: Option<f64>,
    #[allow(missing_docs)]
    #[serde(
        default,
        deserialize_with = "number_or_absent",
        skip_serializing_if = "Option::is_none"
    )]
    pub identity_attack: Option<f64>,
    #[allow(missing_docs)]
    #[serde(
        default,
        deserialize_with = "number_or_absent",
        skip_serializing_if = "Option::is_none"
    )]
    pub sexual_explicit: Option<f64>,
}

/// What one call of `analyze_with` or `analyze_segments_with` may say for itself.
///
/// ```no_run
/// # async fn run(detoxify: detoxify_sh::Detoxify) -> Result<(), detoxify_sh::Error> {
/// use detoxify_sh::AnalyzeOptions;
///
/// let result = detoxify
///     .analyze_with("Ты замечательный человек", AnalyzeOptions::new().model("textdetox"))
///     .await?;
/// # Ok(())
/// # }
/// ```
#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[non_exhaustive]
pub struct AnalyzeOptions {
    /// The model to score this text with, in place of the client's
    /// ([`Builder::model`]). `None` leaves it to the client.
    pub model: Option<String>,
}

impl AnalyzeOptions {
    /// Nothing said: the call is as `analyze` makes it.
    pub fn new() -> Self {
        Self::default()
    }

    /// The model to score this text with, in place of the client's.
    #[must_use]
    pub fn model(mut self, model: impl Into<String>) -> Self {
        self.model = Some(model.into());
        self
    }
}

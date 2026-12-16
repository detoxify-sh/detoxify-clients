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
pub use segments::MAX_TEXT_LENGTH;
pub use store::{Cache, CacheFuture, CacheOperation, CacheStore, DEFAULT_CACHE_TIMEOUT, cache_key};

/// This client's version.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// What the API found in a text.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AnalyzeResult {
    /// The model that produced the scores.
    pub model: String,
    /// The scores.
    pub scores: Scores,
}

/// Probabilities from 0 to 1 that the text is each of these. Your application chooses the
/// thresholds.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Scores {
    #[allow(missing_docs)]
    pub toxicity: f64,
    #[allow(missing_docs)]
    pub severe_toxicity: f64,
    #[allow(missing_docs)]
    pub obscene: f64,
    #[allow(missing_docs)]
    pub threat: f64,
    #[allow(missing_docs)]
    pub insult: f64,
    #[allow(missing_docs)]
    pub identity_attack: f64,
}

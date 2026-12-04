//! A client that blocks the calling thread, for code that does not run in an async runtime.
//! Enabled by the `blocking` feature.
//!
//! ```no_run
//! let detoxify = detoxify_sh::blocking::Detoxify::from_env();
//! let result = detoxify.analyze("You are a wonderful person")?;
//! # Ok::<(), detoxify_sh::Error>(())
//! ```
//!
//! Like `reqwest::blocking`, which it uses, it must not be created, used or dropped inside an
//! async runtime; there, use [`crate::Detoxify`].

use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use reqwest::header::RETRY_AFTER;

use crate::config::{BuildError, Builder, Outcome, Settings};
use crate::segments::worst_of;
use crate::{AnalyzeResult, Error};

pub(crate) type Sleep = Arc<dyn Fn(Duration) + Send + Sync>;

/// The Detoxify API, answering on the calling thread. It behaves exactly as
/// [`crate::Detoxify`] does: the same options, errors, retries and cache. Clones share one
/// connection pool and one cache.
#[derive(Clone)]
pub struct Detoxify {
    inner: Arc<Inner>,
}

struct Inner {
    settings: Settings,
    http: reqwest::blocking::Client,
    sleep: Sleep,
}

impl Detoxify {
    /// A client with the defaults, its key from `DETOXIFY_API_KEY` (anonymous if unset).
    ///
    /// # Panics
    ///
    /// If `DETOXIFY_API_KEY` holds characters a header cannot, or TLS cannot be set up. Use
    /// [`Detoxify::builder`] to handle those as errors.
    pub fn from_env() -> Self {
        Self::builder()
            .build()
            .expect("a client with the default settings")
    }

    /// The same as [`Detoxify::from_env`].
    ///
    /// # Panics
    ///
    /// As [`Detoxify::from_env`] does.
    pub fn new() -> Self {
        Self::from_env()
    }

    /// Configures a client.
    pub fn builder() -> Builder<Self> {
        Builder::new()
    }

    /// The API's address.
    pub fn base_url(&self) -> &str {
        &self.inner.settings.base_url
    }

    /// Scores one piece of text. See [`crate::Detoxify::analyze`].
    pub fn analyze(&self, text: &str) -> Result<AnalyzeResult, Error> {
        self.analyze_segments(text).map(worst_of)
    }

    /// Scores a text segment by segment. See [`crate::Detoxify::analyze_segments`].
    pub fn analyze_segments(&self, text: &str) -> Result<Vec<AnalyzeResult>, Error> {
        self.inner
            .settings
            .segments(text)
            .into_iter()
            .map(|segment| self.analyze_one(segment))
            .collect()
    }

    /// One request's worth of text: from the cache, or from the API with retries.
    fn analyze_one(&self, text: &str) -> Result<AnalyzeResult, Error> {
        let Inner {
            settings,
            http,
            sleep,
        } = &*self.inner;

        if let Some(result) = settings.cached(text) {
            return Ok(result);
        }
        let body = Settings::body(text);
        let mut retry = 0;

        loop {
            let outcome = match http.post(settings.url.clone()).body(body.clone()).send() {
                Err(error) => settings.network(error),
                Ok(response) => {
                    let status = response.status().as_u16();
                    let retry_after = response.headers().get(RETRY_AFTER).cloned();

                    match response.bytes() {
                        Ok(bytes) => Settings::interpret(status, retry_after.as_ref(), &bytes),
                        Err(error) => settings.network(error),
                    }
                }
            };

            match outcome {
                Outcome::Done(result) => {
                    settings.store(text, &result);
                    return Ok(result);
                }
                Outcome::Failed { error, retry: true } if retry < settings.max_retries => {
                    sleep(Settings::delay(&error, retry));
                    retry += 1;
                }
                Outcome::Failed { error, .. } => return Err(error),
            }
        }
    }
}

impl Default for Detoxify {
    /// The same as [`Detoxify::from_env`].
    fn default() -> Self {
        Self::from_env()
    }
}

impl fmt::Debug for Detoxify {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.inner.settings.fmt(f)
    }
}

impl Builder<Detoxify> {
    /// Builds the client.
    pub fn build(self) -> Result<Detoxify, BuildError> {
        let (settings, headers) = self.settings()?;
        let http = reqwest::blocking::Client::builder()
            .default_headers(headers)
            .timeout(settings.timeout)
            // See the async client: the API never redirects.
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(BuildError::Http)?;
        let sleep = self
            .blocking_sleep
            .unwrap_or_else(|| Arc::new(std::thread::sleep));

        Ok(Detoxify {
            inner: Arc::new(Inner {
                settings,
                http,
                sleep,
            }),
        })
    }

    /// How to wait before a retry. For tests; the default is `std::thread::sleep`.
    #[doc(hidden)]
    pub fn sleep(mut self, sleep: impl Fn(Duration) + Send + Sync + 'static) -> Self {
        self.blocking_sleep = Some(Arc::new(sleep));
        self
    }
}

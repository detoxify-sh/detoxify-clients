use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use reqwest::header::RETRY_AFTER;

use crate::config::{BuildError, Builder, Outcome, Settings};
use crate::segments::worst_of;
use crate::{AnalyzeResult, Error};

pub(crate) type Sleep =
    Arc<dyn Fn(Duration) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;

/// The Detoxify API.
///
/// ```no_run
/// # async fn run() -> Result<(), Box<dyn std::error::Error>> {
/// let detoxify = detoxify_sh::Detoxify::from_env(); // reads DETOXIFY_API_KEY
/// let result = detoxify.analyze("You are a wonderful person").await?;
///
/// println!("{}", result.scores.toxicity);
/// # Ok(())
/// # }
/// ```
///
/// Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
/// network failures) are retried, waiting as the API asks or backing off. A call the API
/// served but whose answer was lost on the way back is charged again when retried.
///
/// Results are cached in memory (see [`CacheOptions`](crate::CacheOptions)); errors never are.
/// Cloning is cheap, and clones share one connection pool and one cache, so build one client
/// and clone it into each task or handler.
#[derive(Clone)]
pub struct Detoxify {
    inner: Arc<Inner>,
}

struct Inner {
    settings: Settings,
    http: reqwest::Client,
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

    /// Scores one piece of text. The API says whether it is empty ([`Error::InvalidRequest`]).
    ///
    /// A text too long for one request ([`MAX_TEXT_LENGTH`](crate::MAX_TEXT_LENGTH)) is sent
    /// in segments (see [`Builder::split_long_texts`]), and each score is the highest among
    /// them: a text is as toxic as its worst part. Use [`Detoxify::analyze_segments`] for
    /// each segment's own scores.
    pub async fn analyze(&self, text: &str) -> Result<AnalyzeResult, Error> {
        self.analyze_segments(text).await.map(worst_of)
    }

    /// Scores a text segment by segment: one result for each segment it was sent in, in
    /// order. Always a list, of one result when the text fits in one request (or
    /// [`Builder::split_long_texts`] is off). Segments are sent one after another; the first
    /// error is returned and nothing more is sent.
    pub async fn analyze_segments(&self, text: &str) -> Result<Vec<AnalyzeResult>, Error> {
        let segments = self.inner.settings.segments(text);
        let mut results = Vec::with_capacity(segments.len());

        for segment in segments {
            results.push(self.analyze_one(segment).await?);
        }

        Ok(results)
    }

    /// One request's worth of text: from the cache, or from the API with retries.
    async fn analyze_one(&self, text: &str) -> Result<AnalyzeResult, Error> {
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
            let outcome = match http
                .post(settings.url.clone())
                .body(body.clone())
                .send()
                .await
            {
                Err(error) => settings.network(error),
                Ok(response) => {
                    let status = response.status().as_u16();
                    let retry_after = response.headers().get(RETRY_AFTER).cloned();

                    match response.bytes().await {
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
                    sleep(Settings::delay(&error, retry)).await;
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
        let http = reqwest::Client::builder()
            .default_headers(headers)
            .timeout(settings.timeout)
            // The API never redirects. Following one would turn the POST into a GET, or carry
            // the key to another host; failing as an unexpected response says what happened.
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(BuildError::Http)?;
        let sleep = self
            .sleep
            .unwrap_or_else(|| Arc::new(|duration| Box::pin(tokio::time::sleep(duration))));

        Ok(Detoxify {
            inner: Arc::new(Inner {
                settings,
                http,
                sleep,
            }),
        })
    }

    /// How to wait before a retry. For tests; the default is `tokio::time::sleep`.
    #[doc(hidden)]
    pub fn sleep<F, Fut>(mut self, sleep: F) -> Self
    where
        F: Fn(Duration) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        self.sleep = Some(Arc::new(move |duration| Box::pin(sleep(duration))));
        self
    }
}

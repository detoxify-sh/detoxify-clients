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
use std::sync::{Arc, Mutex};
use std::time::Duration;

use reqwest::header::RETRY_AFTER;

use serde::de::DeserializeOwned;

use crate::config::{ApiRequest, BuildError, Builder, Credential, Outcome, Settings};
use crate::error::BoxError;
use crate::keys::MintedKey;
use crate::results::{DEFAULT_WAIT_TIMEOUT, Waits};
use crate::segments::{max_text_length_of, segments_of, worst_of};
use crate::{
    AnalyzeOptions, AnalyzeResult, AsyncResult, Error, PublishableKey, PublishableKeyParams,
    Submission,
};

pub(crate) type Sleep = Arc<dyn Fn(Duration) + Send + Sync>;
pub(crate) type KeyFn = Arc<dyn Fn() -> Result<String, BoxError> + Send + Sync>;

/// The Detoxify API, answering on the calling thread. It behaves exactly as
/// [`crate::Detoxify`] does: the same options, errors, retries and cache. Clones share one
/// connection pool and one cache.
///
/// A cache store ([`CacheStore`](crate::CacheStore)) is async, so this client drives its
/// futures on the calling thread, with a small runtime of its own. A connection made on
/// another runtime works as long as that runtime is still running. The time limit can end a
/// store's wait, not code that blocks the thread: a store that blocks needs its driver's own
/// timeout.
#[derive(Clone)]
pub struct Detoxify {
    inner: Arc<Inner>,
}

struct Inner {
    settings: Settings,
    http: reqwest::blocking::Client,
    sleep: Sleep,
    key_fn: Option<KeyFn>,
    /// Held while a publishable key is fetched, so calls made together share one fetch.
    fetching_key: Mutex<()>,
    /// What drives a cache store's futures on the calling thread. `None` without a store.
    runtime: Option<tokio::runtime::Runtime>,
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

    /// Server mode. Mints a publishable key. See [`crate::Detoxify::create_publishable_key`].
    pub fn create_publishable_key(
        &self,
        params: PublishableKeyParams,
    ) -> Result<PublishableKey, Error> {
        let settings = &self.inner.settings;

        settings.may_mint()?;
        let body = serde_json::to_vec(&params).expect("the params always serialize");

        self.call::<MintedKey>(&ApiRequest::post(&settings.mint_url, body))
            .map(Into::into)
    }

    /// Server mode. Hands a text over to be scored later, and returns at once with the id its
    /// result will have. See [`crate::Detoxify::submit`].
    pub fn submit(&self, text: &str, environment: &str) -> Result<Submission, Error> {
        self.submit_with(text, environment, AnalyzeOptions::new())
    }

    /// Hands a text over to be scored later by a model of the call's own. See
    /// [`crate::Detoxify::submit_with`].
    pub fn submit_with(
        &self,
        text: &str,
        environment: &str,
        options: AnalyzeOptions,
    ) -> Result<Submission, Error> {
        let settings = &self.inner.settings;
        let model = settings.submitting(environment, &options)?;

        self.call(&settings.submission(text, model, environment))
    }

    /// `submit` for a text of any length, one submission per segment. See
    /// [`crate::Detoxify::submit_large`].
    pub fn submit_large(&self, text: &str, environment: &str) -> Result<Vec<Submission>, Error> {
        self.submit_large_with(text, environment, AnalyzeOptions::new())
    }

    /// `submit_large` with a model of the call's own. See
    /// [`crate::Detoxify::submit_large_with`].
    pub fn submit_large_with(
        &self,
        text: &str,
        environment: &str,
        options: AnalyzeOptions,
    ) -> Result<Vec<Submission>, Error> {
        let settings = &self.inner.settings;
        let model = settings.submitting(environment, &options)?;

        segments_of(text, max_text_length_of(model))
            .into_iter()
            .map(|segment| self.call(&settings.submission(segment, model, environment)))
            .collect()
    }

    /// Server mode. The result of an asynchronous call, by its id. See
    /// [`crate::Detoxify::get_result`].
    pub fn get_result(&self, id: &str) -> Result<AsyncResult, Error> {
        let request = self.inner.settings.result_request(id)?;

        self.call(&request)
    }

    /// Server mode. Asks for a result until it is no longer pending, for up to 60 seconds of
    /// waiting, on the calling thread. See [`crate::Detoxify::wait_for_result`].
    pub fn wait_for_result(&self, id: &str) -> Result<AsyncResult, Error> {
        self.wait_for_result_with(id, DEFAULT_WAIT_TIMEOUT)
    }

    /// `wait_for_result` with a limit of your own on what the waits between asks may add up
    /// to. See [`crate::Detoxify::wait_for_result_with`].
    pub fn wait_for_result_with(&self, id: &str, timeout: Duration) -> Result<AsyncResult, Error> {
        let mut waits = Waits::new(timeout);

        loop {
            let result = self.get_result(id)?;

            if !result.is_pending() {
                return Ok(result);
            }
            (self.inner.sleep)(waits.next()?);
        }
    }

    /// Scores one piece of text. See [`crate::Detoxify::analyze`].
    pub fn analyze(&self, text: &str) -> Result<AnalyzeResult, Error> {
        self.analyze_with(text, AnalyzeOptions::new())
    }

    /// Scores one piece of text with a model of the call's own. See
    /// [`crate::Detoxify::analyze_with`].
    pub fn analyze_with(
        &self,
        text: &str,
        options: AnalyzeOptions,
    ) -> Result<AnalyzeResult, Error> {
        self.analyze_segments_with(text, options).map(worst_of)
    }

    /// Scores a text segment by segment. See [`crate::Detoxify::analyze_segments`].
    pub fn analyze_segments(&self, text: &str) -> Result<Vec<AnalyzeResult>, Error> {
        self.analyze_segments_with(text, AnalyzeOptions::new())
    }

    /// Scores a text segment by segment with a model of the call's own. See
    /// [`crate::Detoxify::analyze_segments_with`].
    pub fn analyze_segments_with(
        &self,
        text: &str,
        options: AnalyzeOptions,
    ) -> Result<Vec<AnalyzeResult>, Error> {
        let settings = &self.inner.settings;
        let model = settings.model_of(&options)?;

        settings
            .segments(text, model)
            .into_iter()
            .map(|segment| self.analyze_one(segment, model))
            .collect()
    }

    /// One request's worth of text: from the cache, or from the API.
    fn analyze_one(&self, text: &str, model: Option<&str>) -> Result<AnalyzeResult, Error> {
        let settings = &self.inner.settings;

        if let (Some(shared), Some(runtime)) = (&settings.shared, &self.inner.runtime) {
            let key = settings.store_key(text, model);

            if let Some(result) = runtime.block_on(shared.get(&key)) {
                return Ok(result);
            }
            let result = self.scores(text, model)?;

            runtime.block_on(shared.set(&key, &result));

            return Ok(result);
        }
        if let Some(result) = settings.cached(text, model) {
            return Ok(result);
        }
        let result = self.scores(text, model)?;

        settings.store(text, model, &result);

        Ok(result)
    }

    /// One request's worth of text, from the API.
    fn scores(&self, text: &str, model: Option<&str>) -> Result<AnalyzeResult, Error> {
        self.call(&ApiRequest::post(
            &self.inner.settings.url,
            Settings::body(text, model),
        ))
    }

    /// One call to the API: its attempts, the waits between them, and one change of key.
    fn call<T: DeserializeOwned>(&self, request: &ApiRequest) -> Result<T, Error> {
        let Inner {
            settings,
            http,
            sleep,
            key_fn,
            ..
        } = &*self.inner;
        let mut retry = 0;
        let mut refreshed = false;

        loop {
            let credential = self.credential()?;
            let headers = settings.headers(request, credential.as_deref())?;
            let mut sending = http
                .request(request.method.clone(), request.url.clone())
                .headers(headers);

            if let Some(body) = &request.body {
                sending = sending.body(body.clone());
            }
            let outcome = match sending.send() {
                Err(error) => settings.network(error),
                Ok(response) => {
                    let status = response.status().as_u16();
                    let retry_after = response.headers().get(RETRY_AFTER).cloned();

                    match response.bytes() {
                        Ok(bytes) => {
                            Settings::interpret(request.ok, status, retry_after.as_ref(), &bytes)
                        }
                        Err(error) => settings.network(error),
                    }
                }
            };

            match (outcome, credential) {
                (Outcome::Done(result), _) => return Ok(result),
                // See the async client: an expired key is replaced once and the request sent
                // again at once.
                (Outcome::Failed { error, .. }, Some(stale))
                    if error.code() == Some("publishable_key_expired")
                        && key_fn.is_some()
                        && !refreshed =>
                {
                    refreshed = true;
                    settings.forget_publishable_key(&stale);
                }
                (Outcome::Failed { error, retry: true }, _) if retry < settings.max_retries => {
                    sleep(Settings::delay(&error, retry));
                    retry += 1;
                }
                (Outcome::Failed { error, .. }, _) => return Err(error),
            }
        }
    }

    /// The publishable key to send, fetched if there is a way to and none is in use.
    fn credential(&self) -> Result<Option<Arc<Credential>>, Error> {
        let Inner {
            settings,
            key_fn,
            fetching_key,
            ..
        } = &*self.inner;
        let (None, Some(key_fn)) = (settings.publishable_key(), key_fn) else {
            return Ok(settings.publishable_key());
        };
        // Threads that need a key together wait here, and all but the first find the key the
        // first one fetched. The lock guards nothing but the turn, so one poisoned by a
        // function that panicked is simply taken.
        let _fetching = fetching_key
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());

        if let Some(fetched) = settings.publishable_key() {
            return Ok(Some(fetched));
        }
        let key = key_fn().map_err(Error::callback)?;

        settings.keep_publishable_key(&key).map(Some)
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
        // A store is async. Its calls are few and short, so one small runtime, driven by
        // whichever thread is calling, is enough; `enable_time` is what its time limit needs.
        let runtime = settings
            .shared
            .is_some()
            .then(|| {
                tokio::runtime::Builder::new_current_thread()
                    .enable_time()
                    .build()
            })
            .transpose()
            .map_err(BuildError::Runtime)?;

        Ok(Detoxify {
            inner: Arc::new(Inner {
                settings,
                http,
                sleep,
                key_fn: self.blocking_key_fn,
                fetching_key: Mutex::new(()),
                runtime,
            }),
        })
    }

    /// Client mode. How to fetch a publishable key, on the calling thread. See
    /// [`Builder::publishable_key_fn`](crate::Builder#method.publishable_key_fn) on the async
    /// client's builder, which this follows.
    pub fn publishable_key_fn<F, E>(mut self, fetch: F) -> Self
    where
        F: Fn() -> Result<String, E> + Send + Sync + 'static,
        E: Into<BoxError>,
    {
        self.blocking_key_fn = Some(Arc::new(move || fetch().map_err(Into::into)));
        self
    }

    /// How to wait before a retry, and between `wait_for_result`'s asks. For tests; the
    /// default is `std::thread::sleep`.
    #[doc(hidden)]
    pub fn sleep(mut self, sleep: impl Fn(Duration) + Send + Sync + 'static) -> Self {
        self.blocking_sleep = Some(Arc::new(sleep));
        self
    }
}

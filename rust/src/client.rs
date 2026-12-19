use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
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

pub(crate) type Sleep =
    Arc<dyn Fn(Duration) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;
pub(crate) type KeyFn =
    Arc<dyn Fn() -> Pin<Box<dyn Future<Output = Result<String, BoxError>> + Send>> + Send + Sync>;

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
/// Results are cached in memory (see [`CacheOptions`](crate::CacheOptions)), or in a store
/// you give ([`CacheStore`](crate::CacheStore)); errors never are.
/// Cloning is cheap, and clones share one connection pool and one cache, so build one client
/// and clone it into each task or handler.
///
/// In an app on someone's device, never use your API key. Your server mints a short-lived
/// publishable key ([`Detoxify::create_publishable_key`]), and the app uses that:
///
/// ```no_run
/// use detoxify_sh::Detoxify;
///
/// # async fn key_from_my_server() -> Result<String, std::io::Error> { Ok(String::new()) }
/// let detoxify = Detoxify::builder()
///     .publishable_key_fn(key_from_my_server)
///     .build()?;
/// # Ok::<(), detoxify_sh::BuildError>(())
/// ```
#[derive(Clone)]
pub struct Detoxify {
    inner: Arc<Inner>,
}

struct Inner {
    settings: Settings,
    http: reqwest::Client,
    sleep: Sleep,
    key_fn: Option<KeyFn>,
    /// Held while a publishable key is fetched, so calls in flight together share one fetch.
    fetching_key: tokio::sync::Mutex<()>,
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

    /// Server mode. Mints a publishable key for an app or a browser to call the API with, so
    /// your API key never leaves your server. Send its `key` to the client. Its calls count
    /// against your account exactly as your own do. Minting is free, is retried like any call
    /// and is never cached.
    ///
    /// ```no_run
    /// # async fn run(detoxify: detoxify_sh::Detoxify) -> Result<(), detoxify_sh::Error> {
    /// use detoxify_sh::PublishableKeyParams;
    ///
    /// let minted = detoxify
    ///     .create_publishable_key(PublishableKeyParams {
    ///         expires_in: Some(600),
    ///         max_units: Some(200),
    ///         ..Default::default()
    ///     })
    ///     .await?;
    ///
    /// println!("{}", minted.key);
    /// # Ok(())
    /// # }
    /// ```
    pub async fn create_publishable_key(
        &self,
        params: PublishableKeyParams,
    ) -> Result<PublishableKey, Error> {
        let settings = &self.inner.settings;

        settings.may_mint()?;
        let body = serde_json::to_vec(&params).expect("the params always serialize");

        self.call::<MintedKey>(&ApiRequest::post(&settings.mint_url, body))
            .await
            .map(Into::into)
    }

    /// Server mode. Hands a text over to be scored later, and returns at once with the id its
    /// result will have. When it is scored, the webhooks of `environment` (one of your
    /// account's environments, such as `production`) are each sent the result: check a
    /// delivery with [`verify_webhook`](crate::verify_webhook). [`Detoxify::get_result`] and
    /// [`Detoxify::wait_for_result`] fetch it by the id. Needs a paid plan
    /// ([`Error::PermissionDenied`] with the code `plan_required` without one). Costs what
    /// `analyze` costs, once it is scored.
    ///
    /// The text is sent whole: one longer than the model takes is refused by the API
    /// ([`Error::InvalidRequest`]). Use [`Detoxify::submit_large`] for those. Nothing is read
    /// from or kept in the cache.
    ///
    /// ```no_run
    /// # async fn run(detoxify: detoxify_sh::Detoxify) -> Result<(), detoxify_sh::Error> {
    /// let submission = detoxify
    ///     .submit("You are a wonderful person", "production")
    ///     .await?;
    ///
    /// println!("{}", submission.id);
    /// # Ok(())
    /// # }
    /// ```
    pub async fn submit(&self, text: &str, environment: &str) -> Result<Submission, Error> {
        self.submit_with(text, environment, AnalyzeOptions::new())
            .await
    }

    /// [`Detoxify::submit`] with what this one call says for itself: its model, which wins
    /// over the client's ([`Builder::model`]).
    pub async fn submit_with(
        &self,
        text: &str,
        environment: &str,
        options: AnalyzeOptions,
    ) -> Result<Submission, Error> {
        let settings = &self.inner.settings;
        let model = settings.submitting(environment, &options)?;

        self.call(&settings.submission(text, model, environment))
            .await
    }

    /// [`Detoxify::submit`] for a text of any length: a text longer than the model takes is
    /// sent in segments, cut as `analyze` cuts it (whatever [`Builder::split_long_texts`]
    /// says), and each segment is a submission of its own, with its own id and its own
    /// delivery. One submission per segment, in order; always a list.
    ///
    /// Segments are sent one after another. The first error is returned and nothing more is
    /// sent, but the segments already taken stay taken: they are scored, charged and
    /// delivered.
    pub async fn submit_large(
        &self,
        text: &str,
        environment: &str,
    ) -> Result<Vec<Submission>, Error> {
        self.submit_large_with(text, environment, AnalyzeOptions::new())
            .await
    }

    /// [`Detoxify::submit_large`] with what this one call says for itself: its model, which
    /// wins over the client's ([`Builder::model`]) and sets where the text is cut.
    pub async fn submit_large_with(
        &self,
        text: &str,
        environment: &str,
        options: AnalyzeOptions,
    ) -> Result<Vec<Submission>, Error> {
        let settings = &self.inner.settings;
        let model = settings.submitting(environment, &options)?;
        let segments = segments_of(text, max_text_length_of(model));
        let mut submissions = Vec::with_capacity(segments.len());

        for segment in segments {
            let request = settings.submission(segment, model, environment);

            submissions.push(self.call(&request).await?);
        }

        Ok(submissions)
    }

    /// Server mode. The result of an asynchronous call, by the id [`Detoxify::submit`]
    /// answered with: [`AsyncResult::Pending`], [`AsyncResult::Completed`] with the scores, or
    /// [`AsyncResult::Failed`] with why. A failed result is returned in `Ok`, not as an error.
    /// An id that is not yours, or is no longer kept (three days after your last call for
    /// it), is an [`Error::Api`] with the code `not_found`. Free, retried like any call and
    /// never cached.
    pub async fn get_result(&self, id: &str) -> Result<AsyncResult, Error> {
        let request = self.inner.settings.result_request(id)?;

        self.call(&request).await
    }

    /// Server mode. Asks for a result until it is no longer pending, and returns it:
    /// completed or failed. It asks at once, then after half a second, then after twice as
    /// long each time up to five seconds. If the waits would add up to more than 60 seconds
    /// ([`DEFAULT_WAIT_TIMEOUT`](crate::DEFAULT_WAIT_TIMEOUT)), it returns an [`Error::Api`]
    /// with the code `wait_timeout`: the result may still come, so ask again later or rely on
    /// your webhook. Dropping the future stops the wait.
    pub async fn wait_for_result(&self, id: &str) -> Result<AsyncResult, Error> {
        self.wait_for_result_with(id, DEFAULT_WAIT_TIMEOUT).await
    }

    /// [`Detoxify::wait_for_result`] with a limit of your own on what the waits between asks
    /// may add up to.
    pub async fn wait_for_result_with(
        &self,
        id: &str,
        timeout: Duration,
    ) -> Result<AsyncResult, Error> {
        let mut waits = Waits::new(timeout);

        loop {
            let result = self.get_result(id).await?;

            if !result.is_pending() {
                return Ok(result);
            }
            (self.inner.sleep)(waits.next()?).await;
        }
    }

    /// Scores one piece of text. The API says whether it is empty ([`Error::InvalidRequest`]).
    ///
    /// A text too long for one request ([`MAX_TEXT_LENGTHS`](crate::MAX_TEXT_LENGTHS)) is
    /// sent in segments (see [`Builder::split_long_texts`]), and each score is the highest
    /// among them: a text is as toxic as its worst part. Use [`Detoxify::analyze_segments`]
    /// for each segment's own scores.
    pub async fn analyze(&self, text: &str) -> Result<AnalyzeResult, Error> {
        self.analyze_with(text, AnalyzeOptions::new()).await
    }

    /// [`Detoxify::analyze`] with what this one call says for itself: its model, which wins
    /// over the client's ([`Builder::model`]).
    pub async fn analyze_with(
        &self,
        text: &str,
        options: AnalyzeOptions,
    ) -> Result<AnalyzeResult, Error> {
        self.analyze_segments_with(text, options)
            .await
            .map(worst_of)
    }

    /// Scores a text segment by segment: one result for each segment it was sent in, in
    /// order. Always a list, of one result when the text fits in one request (or
    /// [`Builder::split_long_texts`] is off). Segments are sent one after another; the first
    /// error is returned and nothing more is sent.
    pub async fn analyze_segments(&self, text: &str) -> Result<Vec<AnalyzeResult>, Error> {
        self.analyze_segments_with(text, AnalyzeOptions::new())
            .await
    }

    /// [`Detoxify::analyze_segments`] with what this one call says for itself: its model,
    /// which wins over the client's ([`Builder::model`]).
    pub async fn analyze_segments_with(
        &self,
        text: &str,
        options: AnalyzeOptions,
    ) -> Result<Vec<AnalyzeResult>, Error> {
        let settings = &self.inner.settings;
        let model = settings.model_of(&options)?;
        let segments = settings.segments(text, model);
        let mut results = Vec::with_capacity(segments.len());

        for segment in segments {
            results.push(self.analyze_one(segment, model).await?);
        }

        Ok(results)
    }

    /// One request's worth of text: from the cache, or from the API.
    async fn analyze_one(&self, text: &str, model: Option<&str>) -> Result<AnalyzeResult, Error> {
        let settings = &self.inner.settings;

        if let Some(shared) = &settings.shared {
            let key = settings.store_key(text, model);

            if let Some(result) = shared.get(&key).await {
                return Ok(result);
            }
            let result = self.scores(text, model).await?;

            shared.set(&key, &result).await;

            return Ok(result);
        }
        if let Some(result) = settings.cached(text, model) {
            return Ok(result);
        }
        let result = self.scores(text, model).await?;

        settings.store(text, model, &result);

        Ok(result)
    }

    /// One request's worth of text, from the API.
    async fn scores(&self, text: &str, model: Option<&str>) -> Result<AnalyzeResult, Error> {
        let request = ApiRequest::post(&self.inner.settings.url, Settings::body(text, model));

        self.call(&request).await
    }

    /// One call to the API: its attempts, the waits between them, and one change of key.
    async fn call<T: DeserializeOwned>(&self, request: &ApiRequest) -> Result<T, Error> {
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
            let credential = self.credential().await?;
            let headers = settings.headers(request, credential.as_deref())?;
            let mut sending = http
                .request(request.method.clone(), request.url.clone())
                .headers(headers);

            if let Some(body) = &request.body {
                sending = sending.body(body.clone());
            }
            let outcome = match sending.send().await {
                Err(error) => settings.network(error),
                Ok(response) => {
                    let status = response.status().as_u16();
                    let retry_after = response.headers().get(RETRY_AFTER).cloned();

                    match response.bytes().await {
                        Ok(bytes) => {
                            Settings::interpret(request.ok, status, retry_after.as_ref(), &bytes)
                        }
                        Err(error) => settings.network(error),
                    }
                }
            };

            match (outcome, credential) {
                (Outcome::Done(result), _) => return Ok(result),
                // An expired publishable key is not a failure to wait out: drop it, so the
                // next turn fetches another and sends the request again at once. Once for
                // each call, so a server handing out dead keys ends in its error, not a loop.
                (Outcome::Failed { error, .. }, Some(stale))
                    if error.code() == Some("publishable_key_expired")
                        && key_fn.is_some()
                        && !refreshed =>
                {
                    refreshed = true;
                    settings.forget_publishable_key(&stale);
                }
                (Outcome::Failed { error, retry: true }, _) if retry < settings.max_retries => {
                    sleep(Settings::delay(&error, retry)).await;
                    retry += 1;
                }
                (Outcome::Failed { error, .. }, _) => return Err(error),
            }
        }
    }

    /// The publishable key to send, fetched if there is a way to and none is in use. `None`
    /// in server mode, where the API key is among the headers every request carries.
    async fn credential(&self) -> Result<Option<Arc<Credential>>, Error> {
        let Inner {
            settings,
            key_fn,
            fetching_key,
            ..
        } = &*self.inner;
        let (None, Some(key_fn)) = (settings.publishable_key(), key_fn) else {
            return Ok(settings.publishable_key());
        };
        // Calls that need a key together wait here, and all but the first find the key the
        // first one fetched. A fetch that fails keeps nothing, so the next call asks again.
        let _fetching = fetching_key.lock().await;

        if let Some(fetched) = settings.publishable_key() {
            return Ok(Some(fetched));
        }
        let key = key_fn().await.map_err(Error::callback)?;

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
                key_fn: self.key_fn,
                fetching_key: tokio::sync::Mutex::new(()),
            }),
        })
    }

    /// Client mode. How to fetch a publishable key: usually a request to a route on your own
    /// server that calls [`Detoxify::create_publishable_key`]. It is called before the first
    /// request that needs a key, and again when the API says the key has expired; the request
    /// is then sent again with the new key. Calls in flight together share one fetch. An
    /// error it returns is the call's error ([`Error::Callback`]), and is not remembered.
    pub fn publishable_key_fn<F, Fut, E>(mut self, fetch: F) -> Self
    where
        F: Fn() -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<String, E>> + Send + 'static,
        E: Into<BoxError>,
    {
        self.key_fn = Some(Arc::new(move || {
            let fetching = fetch();

            Box::pin(async move { fetching.await.map_err(Into::into) })
        }));
        self
    }

    /// How to wait before a retry, and between `wait_for_result`'s asks. For tests; the
    /// default is `tokio::time::sleep`.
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

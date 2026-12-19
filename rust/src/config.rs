//! What the async and blocking clients share: their options, the builder, and every decision
//! about a response (what it means, whether to retry, how long to wait). Only the sending
//! differs between the two.

use std::fmt;
use std::marker::PhantomData;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use reqwest::header::{
    ACCEPT, AUTHORIZATION, CONTENT_TYPE, HeaderMap, HeaderName, HeaderValue, USER_AGENT,
};
use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::device::DeviceKey;
use crate::error::{ApiError, Error, ErrorDetail, NetworkError};
use crate::keys::Mode;
use crate::lru::LruMap;
use crate::segments::{max_text_length_of, segments_of};
use crate::store::{
    Cache, CacheOperation, DEFAULT_CACHE_TIMEOUT, ErrorHook, StoreCache, cache_key,
};
use crate::{AnalyzeOptions, AnalyzeResult, Detoxify, ORIGINAL_MODEL};

/// The production API.
pub const DEFAULT_BASE_URL: &str = "https://api.detoxify.sh";
/// How long one attempt may take, by default.
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(30);
/// How many times a call is retried, by default.
pub const DEFAULT_MAX_RETRIES: u32 = 2;

/// The longest wait a `Retry-After` can ask for; a longer one is waited this long.
const MAX_RETRY_AFTER: Duration = Duration::from_secs(60);

/// Codes that may succeed if the same call is made again.
const RETRIED_CODES: [&str; 6] = [
    "rate_limited",
    "overloaded",
    "auth_unavailable",
    "metering_unavailable",
    "analysis_failed",
    "analysis_timeout",
];

/// How the client keeps the results of recent calls.
///
/// Analyzing the same text again within `max_age` returns the stored result without calling
/// the API, so it is not charged. Errors are never kept.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CacheOptions {
    /// How many results to keep; the least recently used goes first. 0 keeps none.
    pub max_size: usize,
    /// How long a result is kept after it was fetched, however often it is read. `None` keeps
    /// it until it is evicted.
    pub max_age: Option<Duration>,
}

impl CacheOptions {
    /// 1,000 results, each kept six hours.
    pub const DEFAULT: Self = Self {
        max_size: 1000,
        max_age: Some(Duration::from_secs(6 * 60 * 60)),
    };

    /// No cache: every call reaches the API.
    pub const fn disabled() -> Self {
        Self {
            max_size: 0,
            max_age: None,
        }
    }
}

impl Default for CacheOptions {
    fn default() -> Self {
        Self::DEFAULT
    }
}

/// A builder setting was not usable.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum BuildError {
    /// The base URL is not an absolute http or https URL.
    #[error("the base URL is not an absolute http(s) URL: {0}")]
    InvalidBaseUrl(String),
    /// The API key holds characters an HTTP header cannot. The key itself is not repeated.
    #[error("the API key holds characters that cannot be sent in a header")]
    InvalidApiKey,
    /// `max_age` was zero, which would keep nothing; use `CacheOptions::disabled()`.
    #[error("cache max_age must be more than zero, or None")]
    InvalidCacheAge,
    /// The HTTP client could not be created (its TLS setup failed).
    #[error("the HTTP client could not be created")]
    Http(#[source] reqwest::Error),
    /// The blocking client could not start what runs its cache store.
    #[cfg(feature = "blocking")]
    #[cfg_attr(docsrs, doc(cfg(feature = "blocking")))]
    #[error("the cache store's runtime could not be created")]
    Runtime(#[source] std::io::Error),
    /// The settings do not fit the client's mode: an API key in client mode, a publishable key
    /// in server mode, or one kind of key where the other goes. The key is not repeated.
    #[error("{0}")]
    InvalidConfiguration(String),
}

impl From<BuildError> for Error {
    /// A client that could not be built, as the error a call would give: [`Error::Api`] with
    /// the code `invalid_configuration` and no status.
    fn from(error: BuildError) -> Self {
        Error::configuration(error.to_string())
    }
}

const EMPTY_MODEL: &str = "model must be the name of a model, such as \"textdetox\".";
const API_KEY_PREFIX: &str = "dtx_";
const PUBLISHABLE_KEY_PREFIX: &str = "dtxp_";

pub(crate) type Clock = Arc<dyn Fn() -> Instant + Send + Sync>;

enum Key {
    FromEnvironment,
    Given(String),
    Without,
}

/// Configures a client. Start from [`Detoxify::builder`] (or
/// `blocking::Detoxify::builder` with the `blocking` feature).
///
/// ```no_run
/// use std::time::Duration;
/// use detoxify_sh::{CacheOptions, Detoxify};
///
/// let detoxify = Detoxify::builder()
///     .api_key("dtx_…") // default: the DETOXIFY_API_KEY environment variable
///     .base_url("https://api.detoxify.sh") // the default
///     .timeout(Duration::from_secs(30)) // per attempt
///     .max_retries(2)
///     .cache(CacheOptions::default()) // CacheOptions::disabled() turns it off
///     .split_long_texts(true) // the default
///     .model("textdetox") // default: none, which is the API's default model
///     .build()?;
/// # Ok::<(), detoxify_sh::BuildError>(())
/// ```
#[must_use]
pub struct Builder<C = Detoxify> {
    mode: Option<Mode>,
    key: Key,
    publishable_key: Option<String>,
    device_key: Option<DeviceKey>,
    model: Option<String>,
    pub(crate) key_fn: Option<crate::client::KeyFn>,
    #[cfg(feature = "blocking")]
    pub(crate) blocking_key_fn: Option<crate::blocking::KeyFn>,
    base_url: String,
    timeout: Duration,
    max_retries: u32,
    cache: Cache,
    cache_timeout: Duration,
    on_cache_error: Option<ErrorHook>,
    split_long_texts: bool,
    clock: Option<Clock>,
    pub(crate) sleep: Option<crate::client::Sleep>,
    #[cfg(feature = "blocking")]
    pub(crate) blocking_sleep: Option<crate::blocking::Sleep>,
    client: PhantomData<fn() -> C>,
}

impl<C> Builder<C> {
    pub(crate) fn new() -> Self {
        Self {
            mode: None,
            key: Key::FromEnvironment,
            publishable_key: None,
            device_key: None,
            model: None,
            key_fn: None,
            #[cfg(feature = "blocking")]
            blocking_key_fn: None,
            base_url: DEFAULT_BASE_URL.to_string(),
            timeout: DEFAULT_TIMEOUT,
            max_retries: DEFAULT_MAX_RETRIES,
            cache: Cache::Memory(CacheOptions::DEFAULT),
            cache_timeout: DEFAULT_CACHE_TIMEOUT,
            on_cache_error: None,
            split_long_texts: true,
            clock: None,
            sleep: None,
            #[cfg(feature = "blocking")]
            blocking_sleep: None,
            client: PhantomData,
        }
    }

    /// Where the client runs: [`Mode::Server`] or [`Mode::Client`], for an app on someone's
    /// device. In client mode the credential is a publishable key
    /// ([`publishable_key`](Self::publishable_key) or `publishable_key_fn`), and the client
    /// refuses an API key instead of using one where it could leak.
    ///
    /// Without this, a client given a publishable key, a way to fetch one or a device key is
    /// in client mode, and any other is in server mode. Saying the mode is for saying
    /// otherwise: a publishable key given to [`Mode::Server`] is refused.
    pub fn mode(mut self, mode: Mode) -> Self {
        self.mode = Some(mode);
        self
    }

    /// Client mode. A publishable key (`dtxp_…`) from your server. With no way to fetch
    /// another (`publishable_key_fn`), its expiry is the call's error. Given together with
    /// one, it is the key used until it expires.
    pub fn publishable_key(mut self, key: impl Into<String>) -> Self {
        self.publishable_key = Some(key.into());
        self
    }

    /// Client mode. The device key the publishable key is locked to; each request is then
    /// signed with it (a `DPoP` header).
    pub fn device_key(mut self, device_key: DeviceKey) -> Self {
        self.device_key = Some(device_key);
        self
    }

    /// Server mode. Your API key (`dtx_…`). Without this, the `DETOXIFY_API_KEY` environment
    /// variable is used, read when the client is built. An empty key is the same as none.
    pub fn api_key(mut self, key: impl Into<String>) -> Self {
        self.key = Key::Given(key.into());
        self
    }

    /// Calls without a key, even if `DETOXIFY_API_KEY` is set. Anonymous calls get a small
    /// daily allowance.
    pub fn no_api_key(mut self) -> Self {
        self.key = Key::Without;
        self
    }

    /// The model to score with, for every call that does not name one itself
    /// ([`AnalyzeOptions`]): `textdetox`, say, which reads many languages, returns only
    /// `toxicity`, needs a paid plan and costs more units. Default: none, which is the API's
    /// default model (`original`). The name is sent as given.
    pub fn model(mut self, model: impl Into<String>) -> Self {
        self.model = Some(model.into());
        self
    }

    /// The API's address. Defaults to [`DEFAULT_BASE_URL`].
    pub fn base_url(mut self, url: impl Into<String>) -> Self {
        self.base_url = url.into();
        self
    }

    /// How long one attempt may take, from connecting to the end of the answer. Default 30 s.
    pub fn timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    /// How many times to retry a call that may succeed if retried. Default 2.
    pub fn max_retries(mut self, retries: u32) -> Self {
        self.max_retries = retries;
        self
    }

    /// How to keep recent results. Default: 1,000 in memory, each for six hours.
    /// [`CacheOptions::disabled()`] turns it off.
    ///
    /// Or a store ([`CacheStore`](crate::CacheStore), by value or in an `Arc`), to keep
    /// results somewhere processes can share, such as Redis or a database table: see
    /// [`cache`](crate::cache). The client then keeps results there and not in memory. A
    /// store that fails or is slow never fails a call.
    pub fn cache(mut self, cache: impl Into<Cache>) -> Self {
        self.cache = cache.into();
        self
    }

    /// How long one read or write of a cache store may take. Default 250 ms
    /// ([`DEFAULT_CACHE_TIMEOUT`](crate::DEFAULT_CACHE_TIMEOUT)). Past it a read is a miss
    /// and a write is dropped. The memory cache has no use for it.
    pub fn cache_timeout(mut self, timeout: Duration) -> Self {
        self.cache_timeout = timeout;
        self
    }

    /// Told when a cache store fails or is too slow, with which operation it was. Nothing is
    /// logged otherwise. The call goes on either way, also if this panics.
    pub fn on_cache_error(
        mut self,
        hook: impl Fn(&(dyn std::error::Error + Send + Sync + 'static), CacheOperation)
        + Send
        + Sync
        + 'static,
    ) -> Self {
        self.on_cache_error = Some(Arc::new(hook));
        self
    }

    /// Whether a text longer than the model takes in one request
    /// ([`MAX_TEXT_LENGTHS`](crate::MAX_TEXT_LENGTHS)) is sent as several, cut between sentences
    /// where it can be. Default true. Each segment is a request of its own, and is charged as
    /// one. With `false` a long text is sent whole and the API refuses it
    /// ([`Error::InvalidRequest`](crate::Error::InvalidRequest)).
    pub fn split_long_texts(mut self, split: bool) -> Self {
        self.split_long_texts = split;
        self
    }

    /// The monotonic clock the cache ages entries by. For tests.
    #[doc(hidden)]
    pub fn clock(mut self, clock: impl Fn() -> Instant + Send + Sync + 'static) -> Self {
        self.clock = Some(Arc::new(clock));
        self
    }

    /// Everything but the HTTP client, checked, and the headers every request carries.
    pub(crate) fn settings(&self) -> Result<(Settings, HeaderMap), BuildError> {
        let base = self.base_url.trim_end_matches('/');
        let url = reqwest::Url::parse(&format!("{base}/v1/analyze"))
            .ok()
            .filter(|url| matches!(url.scheme(), "http" | "https") && url.has_host())
            .ok_or_else(|| BuildError::InvalidBaseUrl(self.base_url.clone()))?;
        let refused = |message: &str| Err(BuildError::InvalidConfiguration(message.to_string()));

        if self.model.as_deref() == Some("") {
            return refused(EMPTY_MODEL);
        }
        #[cfg(feature = "blocking")]
        let refreshable = self.key_fn.is_some() || self.blocking_key_fn.is_some();
        #[cfg(not(feature = "blocking"))]
        let refreshable = self.key_fn.is_some();
        // Unsaid, the mode is what the credentials say: a publishable key, a way to fetch one
        // or a device key is only ever given to an app.
        let for_an_app = self.publishable_key.is_some() || self.device_key.is_some() || refreshable;
        let mode = self.mode.unwrap_or(if for_an_app {
            Mode::Client
        } else {
            Mode::Server
        });
        let mut publishable_key = None;
        let key = match mode {
            Mode::Client => {
                if matches!(&self.key, Key::Given(key) if !key.is_empty()) {
                    return refused(
                        "An API key must not be used in client mode: anyone using the app could \
                         read it. Mint a publishable key on your server (create_publishable_key) \
                         and pass it as publishable_key.",
                    );
                }
                if let Some(key) = &self.publishable_key {
                    publishable_key = Some(Arc::new(Credential::new(key).map_err(|error| {
                        BuildError::InvalidConfiguration(error.message().to_string())
                    })?));
                }
                // The environment is not read at all: it may hold a server's variable.
                None
            }
            Mode::Server => {
                if for_an_app {
                    return refused(
                        "publishable_key, publishable_key_fn and device_key are for client mode: \
                         leave the mode unset, or set mode(Mode::Client).",
                    );
                }
                let key = match &self.key {
                    Key::FromEnvironment => std::env::var("DETOXIFY_API_KEY").ok(),
                    Key::Given(key) => Some(key.clone()),
                    Key::Without => None,
                }
                .filter(|key| !key.is_empty());

                if key
                    .as_ref()
                    .is_some_and(|key| key.starts_with(PUBLISHABLE_KEY_PREFIX))
                {
                    return refused(
                        "A publishable key is for client mode: pass it as publishable_key.",
                    );
                }
                key
            }
        };
        let mint_url = reqwest::Url::parse(&format!("{base}/v1/publishable-keys"))
            .map_err(|_| BuildError::InvalidBaseUrl(self.base_url.clone()))?;
        // What a device proof names: the address without its query or fragment.
        let mut proof_url = url.clone();

        proof_url.set_query(None);
        proof_url.set_fragment(None);
        let mut headers = HeaderMap::new();

        // The content type is each request's own (`Settings::headers`): one without a body
        // has none.
        headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
        headers.insert(USER_AGENT, HeaderValue::from_static(USER_AGENT_VALUE));
        if let Some(key) = &key {
            let mut value = HeaderValue::from_str(&format!("Bearer {key}"))
                .map_err(|_| BuildError::InvalidApiKey)?;

            // Kept out of reqwest's own Debug output of the headers.
            value.set_sensitive(true);
            headers.insert(AUTHORIZATION, value);
        }
        let (cache, shared) = match &self.cache {
            Cache::Memory(options) => {
                if options.max_age == Some(Duration::ZERO) {
                    return Err(BuildError::InvalidCacheAge);
                }
                let cache = (options.max_size > 0)
                    .then(|| Mutex::new(LruMap::new(options.max_size, options.max_age)));

                (cache, None)
            }
            // In the store and not in memory: two copies would disagree about what is kept.
            Cache::Store(store) => {
                let shared = StoreCache {
                    store: store.clone(),
                    timeout: self.cache_timeout,
                    on_error: self.on_cache_error.clone(),
                };

                (None, Some(shared))
            }
        };
        let settings = Settings {
            mode,
            base_url: base.to_string(),
            url,
            mint_url,
            proof_url: proof_url.into(),
            has_key: key.is_some(),
            publishable_key: Mutex::new(publishable_key),
            device_key: self.device_key.clone(),
            model: self.model.clone(),
            timeout: self.timeout,
            max_retries: self.max_retries,
            split_long_texts: self.split_long_texts,
            cache,
            shared,
            clock: self.clock.clone().unwrap_or_else(|| Arc::new(Instant::now)),
        };

        Ok((settings, headers))
    }
}

impl<C> fmt::Debug for Builder<C> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        // By hand, so the key never appears.
        let key = match self.key {
            Key::FromEnvironment => "from DETOXIFY_API_KEY",
            Key::Given(_) => "given",
            Key::Without => "none",
        };

        f.debug_struct("Builder")
            .field("mode", &self.mode)
            .field("api_key", &key)
            .field("base_url", &self.base_url)
            .field("model", &self.model)
            .field("timeout", &self.timeout)
            .field("max_retries", &self.max_retries)
            .field("cache", &self.cache)
            .field("split_long_texts", &self.split_long_texts)
            .finish_non_exhaustive()
    }
}

/// `detoxify-sh-rust/<version> (rust)`. The compiler's version is not available to a crate
/// without a build script, and one is not worth it for a User-Agent.
const USER_AGENT_VALUE: &str = concat!("detoxify-sh-rust/", env!("CARGO_PKG_VERSION"), " (rust)");

/// A built client's settings, shared by its clones.
pub(crate) struct Settings {
    pub(crate) mode: Mode,
    pub(crate) base_url: String,
    pub(crate) url: reqwest::Url,
    pub(crate) mint_url: reqwest::Url,
    proof_url: String,
    pub(crate) has_key: bool,
    /// Client mode: the publishable key in use. Each client's own fetch replaces it.
    publishable_key: Mutex<Option<Arc<Credential>>>,
    device_key: Option<DeviceKey>,
    /// The model calls are scored with unless they name one; `None` for the API's default.
    model: Option<String>,
    pub(crate) timeout: Duration,
    pub(crate) max_retries: u32,
    split_long_texts: bool,
    cache: Option<Mutex<LruMap<String, AnalyzeResult>>>,
    /// A store given in place of the memory cache.
    pub(crate) shared: Option<StoreCache>,
    clock: Clock,
}

/// A publishable key, checked, and the header that carries it.
pub(crate) struct Credential {
    key: String,
    header: HeaderValue,
}

impl Credential {
    /// A publishable key as given or fetched, or the reason it cannot be one. The reasons are
    /// fixed text, so the key is never in the error.
    fn new(key: &str) -> Result<Self, Error> {
        if key.is_empty() {
            return Err(Error::configuration(
                "The publishable key must not be empty (dtxp_…).",
            ));
        }
        if key.starts_with(API_KEY_PREFIX) {
            return Err(Error::configuration(
                "That is an API key, not a publishable key. An API key must never reach an app or \
                 a device: have your server mint a publishable key (create_publishable_key) and \
                 send that.",
            ));
        }
        let mut header = HeaderValue::from_str(&format!("Bearer {key}")).map_err(|_| {
            Error::configuration(
                "The publishable key holds characters that cannot be sent in a header.",
            )
        })?;

        header.set_sensitive(true);

        Ok(Self {
            key: key.to_string(),
            header,
        })
    }
}

/// One request to the API: how it is sent, and the one status that is its answer.
pub(crate) struct ApiRequest {
    pub(crate) method: reqwest::Method,
    pub(crate) url: reqwest::Url,
    /// JSON, or `None` for a request that has no body (and so no content type).
    pub(crate) body: Option<Vec<u8>>,
    /// The status whose body is what was asked for. Any other is an error, or unexpected.
    pub(crate) ok: u16,
}

impl ApiRequest {
    /// A JSON body sent to be answered at once, with a 200.
    pub(crate) fn post(url: &reqwest::Url, body: Vec<u8>) -> Self {
        Self {
            method: reqwest::Method::POST,
            url: url.clone(),
            body: Some(body),
            ok: 200,
        }
    }
}

/// What one attempt came to.
pub(crate) enum Outcome<T> {
    Done(T),
    Failed { error: Error, retry: bool },
}

const DPOP: HeaderName = HeaderName::from_static("dpop");

impl Settings {
    /// The model in force for a call: the call's own, else the client's, else none.
    pub(crate) fn model_of<'a>(
        &'a self,
        options: &'a AnalyzeOptions,
    ) -> Result<Option<&'a str>, Error> {
        match options.model.as_deref() {
            Some("") => Err(Error::configuration(EMPTY_MODEL)),
            Some(model) => Ok(Some(model)),
            None => Ok(self.model.as_deref()),
        }
    }

    /// The text as the requests it is sent in, in order: always at least one. A text is cut
    /// at the limit of the model it is sent to.
    pub(crate) fn segments<'a>(&self, text: &'a str, model: Option<&str>) -> Vec<&'a str> {
        if self.split_long_texts {
            segments_of(text, max_text_length_of(model))
        } else {
            vec![text]
        }
    }

    pub(crate) fn cached(&self, text: &str, model: Option<&str>) -> Option<AnalyzeResult> {
        let cache = self.cache.as_ref()?;
        let now = (self.clock)();

        lock(cache)
            .get(memory_key(text, model).as_str(), now)
            .cloned()
    }

    pub(crate) fn store(&self, text: &str, model: Option<&str>, result: &AnalyzeResult) {
        if let Some(cache) = &self.cache {
            let now = (self.clock)();

            lock(cache).insert(memory_key(text, model), result.clone(), now);
        }
    }

    /// The key a store keeps this text's result under.
    pub(crate) fn store_key(&self, text: &str, model: Option<&str>) -> String {
        cache_key(&self.base_url, model, text)
    }

    /// The publishable key in use, if there is one yet.
    pub(crate) fn publishable_key(&self) -> Option<Arc<Credential>> {
        lock_key(&self.publishable_key).clone()
    }

    /// Takes a key the caller's function fetched into use, unless it is not one.
    pub(crate) fn keep_publishable_key(&self, key: &str) -> Result<Arc<Credential>, Error> {
        let credential = Arc::new(Credential::new(key)?);

        *lock_key(&self.publishable_key) = Some(credential.clone());

        Ok(credential)
    }

    /// Drops a key the API called expired, unless a call beside this one has replaced it
    /// already.
    pub(crate) fn forget_publishable_key(&self, stale: &Arc<Credential>) {
        let mut current = lock_key(&self.publishable_key);

        if current
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, stale))
        {
            *current = None;
        }
    }

    /// The headers one attempt adds to those every request carries: the content type of a
    /// request that has a body, the publishable key, and with a device key a proof signed for
    /// this attempt alone.
    pub(crate) fn headers(
        &self,
        request: &ApiRequest,
        credential: Option<&Credential>,
    ) -> Result<HeaderMap, Error> {
        let mut headers = HeaderMap::new();

        if request.body.is_some() {
            headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
        }
        let Some(credential) = credential else {
            return Ok(headers);
        };

        headers.insert(AUTHORIZATION, credential.header.clone());
        if let Some(device_key) = &self.device_key {
            let proof = device_key
                .proof("POST", &self.proof_url, &credential.key)
                .map_err(Error::callback)?;
            let mut value = HeaderValue::from_str(&proof)
                .expect("base64url and dots are all a header can hold");

            value.set_sensitive(true);
            headers.insert(DPOP, value);
        }

        Ok(headers)
    }

    /// Whether this client may mint, or why not.
    pub(crate) fn may_mint(&self) -> Result<(), Error> {
        if self.mode != Mode::Server {
            return Err(Error::configuration(
                "A client in client mode cannot mint publishable keys: do it on your server.",
            ));
        }
        if !self.has_key {
            return Err(Error::configuration(
                "Minting a publishable key needs your API key.",
            ));
        }

        Ok(())
    }

    /// Asynchronous calls and their results are a server's: the API refuses a publishable key
    /// for them, so a client in client mode says so before sending anything.
    fn server_only(&self, what: &str) -> Result<(), Error> {
        if self.mode != Mode::Server {
            return Err(Error::configuration(format!(
                "A client in client mode cannot {what}: do it on your server, with your API key."
            )));
        }

        Ok(())
    }

    /// What `submit` and `submit_large` check before sending anything, and the model in force.
    pub(crate) fn submitting<'a>(
        &'a self,
        environment: &str,
        options: &'a AnalyzeOptions,
    ) -> Result<Option<&'a str>, Error> {
        self.server_only("make an asynchronous call")?;
        if environment.is_empty() {
            return Err(Error::configuration(
                "submit takes the environment whose webhooks get the result, such as                  \"production\".",
            ));
        }

        self.model_of(options)
    }

    /// One text handed over to be scored later. Taken (a 202), to be answered later: scores
    /// at once (a 200) are not what was asked for.
    pub(crate) fn submission(
        &self,
        text: &str,
        model: Option<&str>,
        environment: &str,
    ) -> ApiRequest {
        let body = match model {
            Some(model) => {
                serde_json::json!({ "text": text, "model": model, "environment": environment })
            }
            None => serde_json::json!({ "text": text, "environment": environment }),
        };

        ApiRequest {
            method: reqwest::Method::POST,
            url: self.url.clone(),
            body: Some(
                serde_json::to_vec(&body).expect("a JSON object of strings always serializes"),
            ),
            ok: 202,
        }
    }

    /// The request for a result by its id, or why this client may not make it.
    pub(crate) fn result_request(&self, id: &str) -> Result<ApiRequest, Error> {
        self.server_only("fetch a result")?;
        if id.is_empty() {
            return Err(Error::configuration(
                "get_result takes the result's id, as submit answered with it.",
            ));
        }
        let url = format!("{}/v1/results/{}", self.base_url, path_segment(id));

        Ok(ApiRequest {
            method: reqwest::Method::GET,
            url: reqwest::Url::parse(&url).expect("the base URL parsed, and the id is escaped"),
            body: None,
            ok: 200,
        })
    }

    pub(crate) fn body(text: &str, model: Option<&str>) -> Vec<u8> {
        // No model named is no `model` sent: the request it always was.
        let body = match model {
            Some(model) => serde_json::json!({ "text": text, "model": model }),
            None => serde_json::json!({ "text": text }),
        };

        serde_json::to_vec(&body).expect("a JSON object of strings always serializes")
    }

    /// What a response means, to a request whose answer is the status `ok`.
    pub(crate) fn interpret<T: DeserializeOwned>(
        ok: u16,
        status: u16,
        retry_after: Option<&HeaderValue>,
        body: &[u8],
    ) -> Outcome<T> {
        let retry_after = retry_after
            .and_then(|value| value.to_str().ok())
            .and_then(parse_retry_after);
        let json: Option<Value> = serde_json::from_slice(body).ok();

        // A 200 in answer to `submit`, or a 202 in answer to `analyze`, is not what was asked
        // for, and falls through to "unexpected" below.
        if status == ok {
            // Fields beyond those the result has (the model and its scores) are ignored.
            return match json.and_then(|json| serde_json::from_value(json).ok()) {
                Some(result) => Outcome::Done(result),
                None => Outcome::Failed {
                    error: unexpected(status, retry_after),
                    retry: false,
                },
            };
        }

        match json
            .as_ref()
            .and_then(|json| read_error(json, status, retry_after))
        {
            Some(error) => Outcome::Failed {
                retry: RETRIED_CODES.contains(&error.code.as_str()),
                error: Error::from_api(error),
            },
            // A proxy's page in front of the API: worth another try when it says the API is
            // briefly away.
            None => Outcome::Failed {
                error: unexpected(status, retry_after),
                retry: (502..=504).contains(&status),
            },
        }
    }

    pub(crate) fn network<T>(&self, error: reqwest::Error) -> Outcome<T> {
        Outcome::Failed {
            error: Error::Network(NetworkError::new(self.timeout, error.is_timeout(), error)),
            retry: true,
        }
    }

    /// How long to wait before retry number `retry` (0, 1, ...): as long as the API asked, up
    /// to a minute, or else an exponential backoff from half a second with jitter.
    pub(crate) fn delay(error: &Error, retry: u32) -> Duration {
        match error.retry_after() {
            Some(asked) => asked.min(MAX_RETRY_AFTER),
            None => Duration::from_secs_f64(0.5 * 2f64.powi(retry as i32) * (0.5 + jitter())),
        }
    }
}

impl fmt::Debug for Settings {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Detoxify")
            .field("mode", &self.mode)
            .field("base_url", &self.base_url)
            .field("model", &self.model)
            .field("has_api_key", &self.has_key)
            .field("timeout", &self.timeout)
            .field("max_retries", &self.max_retries)
            .field("cache", &(self.cache.is_some() || self.shared.is_some()))
            .field("split_long_texts", &self.split_long_texts)
            .finish()
    }
}

/// An id as one segment of a path, whatever it holds: every byte but letters, digits and
/// `-._~` percent-encoded, so no id can name another path.
fn path_segment(id: &str) -> String {
    let mut segment = String::with_capacity(id.len());

    for byte in id.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            segment.push(byte as char);
        } else {
            segment.push_str(&format!("%{byte:02X}"));
        }
    }

    segment
}

/// The memory cache's key: one model's result for a text is never another's, and no model is
/// the default model. The model's length comes first so that no text can be mistaken for a
/// model and a text.
fn memory_key(text: &str, model: Option<&str>) -> String {
    let model = model.unwrap_or(ORIGINAL_MODEL);

    format!("{}:{model}{text}", model.len())
}

/// The cache's lock. A panic while it was held may have left the map half changed, so a
/// poisoned cache is emptied and used again rather than trusted or given up.
fn lock<T>(cache: &Mutex<LruMap<String, T>>) -> MutexGuard<'_, LruMap<String, T>> {
    cache.lock().unwrap_or_else(|poisoned| {
        let mut map = poisoned.into_inner();

        map.clear();
        cache.clear_poison();
        map
    })
}

/// The key's lock. It guards one assignment, so a panic elsewhere while it was held cannot
/// have left it half changed, and a poisoned lock is simply used.
fn lock_key(key: &Mutex<Option<Arc<Credential>>>) -> MutexGuard<'_, Option<Arc<Credential>>> {
    key.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn unexpected(status: u16, retry_after: Option<Duration>) -> Error {
    Error::Api(ApiError {
        code: "unexpected_response".to_string(),
        status,
        message: format!("The API answered with an unexpected response (HTTP {status})."),
        details: None,
        help_url: None,
        retry_after,
    })
}

/// The contract's error shape, `{ error: { code, message, details?, help_url? } }`.
fn read_error(json: &Value, status: u16, retry_after: Option<Duration>) -> Option<ApiError> {
    let error = json.get("error")?.as_object()?;
    let text = |value: &Value| match value {
        Value::String(text) => text.clone(),
        other => other.to_string(),
    };
    let details = error
        .get("details")
        .and_then(Value::as_array)
        .map(|details| {
            details
                .iter()
                .filter_map(Value::as_object)
                .map(|detail| ErrorDetail {
                    path: detail.get("path").map(text).unwrap_or_default(),
                    message: detail.get("message").map(text).unwrap_or_default(),
                })
                .collect()
        });

    Some(ApiError {
        code: error.get("code")?.as_str()?.to_string(),
        status,
        message: error.get("message")?.as_str()?.to_string(),
        details,
        help_url: error
            .get("help_url")
            .and_then(Value::as_str)
            .map(str::to_string),
        retry_after,
    })
}

/// `Retry-After` from either form it may take: seconds, or an HTTP date.
fn parse_retry_after(value: &str) -> Option<Duration> {
    let value = value.trim();

    if !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_digit()) {
        return value.parse().ok().map(Duration::from_secs);
    }
    let at = parse_http_date(value)?;
    let now = SystemTime::now().duration_since(UNIX_EPOCH).ok()?;
    let wait = Duration::from_secs(at).saturating_sub(now);

    // Whole seconds, rounded up, as the header's other form is.
    Some(Duration::from_secs(
        wait.as_secs() + u64::from(wait.subsec_nanos() > 0),
    ))
}

/// Seconds since the epoch for an IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`), the only form
/// a server may send. Parsed here to avoid a dependency for one header.
fn parse_http_date(value: &str) -> Option<u64> {
    let parts: Vec<&str> = value.split_ascii_whitespace().collect();
    let [_, day, month, year, time, "GMT"] = parts.as_slice() else {
        return None;
    };
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let month = MONTHS.iter().position(|name| name == month)? as i64 + 1;
    let day: i64 = day.parse().ok()?;
    let year: i64 = year.parse().ok()?;
    let mut clock = time.split(':').map(|part| part.parse::<i64>().ok());
    let (hours, minutes, seconds) = (clock.next()??, clock.next()??, clock.next()??);

    if clock.next().is_some() || !(1..=31).contains(&day) || hours > 23 || minutes > 59 {
        return None;
    }
    // Days from the civil date (Howard Hinnant's algorithm).
    let shifted = if month <= 2 { year - 1 } else { year };
    let era = shifted.div_euclid(400);
    let year_of_era = shifted - era * 400;
    let day_of_year = (153 * ((month + 9) % 12) + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    let days = era * 146_097 + day_of_era - 719_468;

    u64::try_from(days * 86_400 + hours * 3600 + minutes * 60 + seconds).ok()
}

/// A number in [0, 1) for backoff jitter. Each `RandomState` is seeded differently, which is
/// randomness enough to spread retries and saves a dependency on `rand`.
fn jitter() -> f64 {
    use std::hash::{BuildHasher, Hasher};

    let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();

    hasher.write_u128(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |since| since.as_nanos()),
    );
    (hasher.finish() >> 11) as f64 / (1u64 << 53) as f64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn user_agent_names_the_client_and_version() {
        assert_eq!(
            USER_AGENT_VALUE,
            format!("detoxify-sh-rust/{} (rust)", env!("CARGO_PKG_VERSION"))
        );
    }

    #[test]
    fn defaults() {
        let builder = Detoxify::builder().no_api_key();
        let (settings, headers) = builder.settings().unwrap();

        assert_eq!(settings.url.as_str(), "https://api.detoxify.sh/v1/analyze");
        assert_eq!(settings.timeout, Duration::from_secs(30));
        assert_eq!(settings.max_retries, 2);
        assert!(settings.cache.is_some());
        assert!(settings.split_long_texts);
        assert!(!headers.contains_key(AUTHORIZATION));
        assert_eq!(
            CacheOptions::default(),
            CacheOptions {
                max_size: 1000,
                max_age: Some(Duration::from_secs(21_600))
            }
        );
    }

    #[test]
    fn base_url_loses_trailing_slashes_and_must_be_http() {
        let (settings, _) = Detoxify::builder()
            .base_url("http://localhost:8787/case/x//")
            .settings()
            .unwrap();

        assert_eq!(
            settings.url.as_str(),
            "http://localhost:8787/case/x/v1/analyze"
        );
        for bad in ["api.detoxify.sh", "ftp://example.test", "not a url"] {
            assert!(matches!(
                Detoxify::builder().base_url(bad).settings(),
                Err(BuildError::InvalidBaseUrl(_))
            ));
        }
    }

    #[test]
    fn a_given_key_is_sent_and_an_empty_one_is_none() {
        let (_, headers) = Detoxify::builder().api_key("dtx_abc").settings().unwrap();

        assert_eq!(headers[AUTHORIZATION], "Bearer dtx_abc");
        assert!(headers[AUTHORIZATION].is_sensitive());
        let (settings, headers) = Detoxify::builder().api_key("").settings().unwrap();

        assert!(!settings.has_key);
        assert!(!headers.contains_key(AUTHORIZATION));
    }

    #[test]
    fn a_key_that_cannot_be_a_header_is_refused_without_repeating_it() {
        let error = Detoxify::builder()
            .api_key("dtx_secret\nvalue")
            .settings()
            .unwrap_err();

        assert!(matches!(error, BuildError::InvalidApiKey));
        assert!(!format!("{error} {error:?}").contains("dtx_secret"));
    }

    #[test]
    fn debug_forms_never_show_the_key() {
        let builder = Detoxify::builder().api_key("dtx_secret_key");

        assert!(!format!("{builder:?}").contains("dtx_secret_key"));
        let client = builder.build().unwrap();

        assert!(!format!("{client:?}").contains("dtx_secret_key"));
        assert!(format!("{client:?}").contains("has_api_key: true"));
    }

    #[test]
    fn cache_settings() {
        let (settings, _) = Detoxify::builder()
            .cache(CacheOptions::disabled())
            .settings()
            .unwrap();

        assert!(settings.cache.is_none());
        assert!(matches!(
            Detoxify::builder()
                .cache(CacheOptions {
                    max_size: 5,
                    max_age: Some(Duration::ZERO)
                })
                .settings(),
            Err(BuildError::InvalidCacheAge)
        ));
    }

    #[test]
    fn retry_after_takes_seconds_or_a_date() {
        assert_eq!(parse_retry_after("120"), Some(Duration::from_secs(120)));
        assert_eq!(parse_retry_after(" 3 "), Some(Duration::from_secs(3)));
        assert_eq!(parse_retry_after(""), None);
        assert_eq!(parse_retry_after("soon"), None);
        assert_eq!(parse_retry_after("-1"), None);
        assert_eq!(
            parse_retry_after("Sun, 06 Nov 1994 08:49:37 GMT"),
            Some(Duration::ZERO)
        );
        assert_eq!(
            parse_http_date("Sun, 06 Nov 1994 08:49:37 GMT"),
            Some(784_111_777)
        );
        assert_eq!(
            parse_http_date("Thu, 29 Feb 2024 23:59:59 GMT"),
            Some(1_709_251_199)
        );
        let later = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs()
            + 90;
        let wait = parse_retry_after(&http_date(later)).unwrap().as_secs();

        assert!((89..=90).contains(&wait), "{wait}");
    }

    fn http_date(seconds: u64) -> String {
        // Inverse of the parser, for the test only: civil from days.
        let days = (seconds / 86_400) as i64;
        let rest = seconds % 86_400;
        let z = days + 719_468;
        let era = z.div_euclid(146_097);
        let doe = z - era * 146_097;
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let day = doy - (153 * mp + 2) / 5 + 1;
        let month = if mp < 10 { mp + 3 } else { mp - 9 };
        let year = yoe + era * 400 + i64::from(month <= 2);
        let names = [
            "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
        ];

        format!(
            "Mon, {day:02} {} {year} {:02}:{:02}:{:02} GMT",
            names[(month - 1) as usize],
            rest / 3600,
            rest % 3600 / 60,
            rest % 60
        )
    }

    #[test]
    fn backoff_doubles_within_its_jitter_and_retry_after_is_capped() {
        let busy = Settings::interpret::<AnalyzeResult>(
            200,
            503,
            None,
            br#"{"error":{"code":"overloaded","message":"Busy."}}"#,
        );
        let Outcome::Failed { error, retry: true } = busy else {
            panic!("overloaded is retried");
        };

        for retry in 0..5 {
            for _ in 0..50 {
                let seconds = Settings::delay(&error, retry).as_secs_f64();
                let base = 2f64.powi(retry as i32);

                assert!(
                    seconds >= 0.25 * base && seconds <= 0.75 * base,
                    "{seconds}"
                );
            }
        }
        let asked = Settings::interpret::<AnalyzeResult>(
            200,
            429,
            Some(&HeaderValue::from_static("3600")),
            br#"{"error":{"code":"rate_limited","message":"Slow."}}"#,
        );
        let Outcome::Failed { error, .. } = asked else {
            panic!("an error");
        };

        assert_eq!(Settings::delay(&error, 0), Duration::from_secs(60));
    }

    #[test]
    fn interprets_responses() {
        let fine = br#"{"model":"original","request_id":"x","scores":{"toxicity":0.1,"severe_toxicity":0,"obscene":0,"threat":0,"insult":0,"identity_attack":0,"new":1}}"#;

        assert!(matches!(
            Settings::interpret::<AnalyzeResult>(200, 200, None, fine),
            Outcome::Done(_)
        ));
        // The default model's answer is read like any other's: toxicity alone is a result.
        assert!(matches!(
            Settings::interpret::<AnalyzeResult>(
                200,
                200,
                None,
                br#"{"model":"original","scores":{"toxicity":0.4}}"#
            ),
            Outcome::Done(AnalyzeResult { scores, .. })
                if scores.toxicity == 0.4 && scores.insult.is_none()
        ));
        for (status, body, code, retried) in [
            (
                200,
                &b"{\"model\":\"original\"}"[..],
                "unexpected_response",
                false,
            ),
            (502, b"<html></html>", "unexpected_response", true),
            (500, b"<html></html>", "unexpected_response", false),
            (
                500,
                br#"{"error":{"code":"internal_error","message":"x"}}"#,
                "internal_error",
                false,
            ),
            (
                418,
                br#"{"error":{"code":"new_code","message":"x"}}"#,
                "new_code",
                false,
            ),
            (
                429,
                br#"{"error":{"code":"quota_exceeded","message":"x"}}"#,
                "quota_exceeded",
                false,
            ),
            (
                504,
                br#"{"error":{"code":"analysis_timeout","message":"x"}}"#,
                "analysis_timeout",
                true,
            ),
        ] {
            let Outcome::Failed { error, retry } =
                Settings::interpret::<AnalyzeResult>(200, status, None, body)
            else {
                panic!("{status} is an error");
            };

            assert_eq!(
                (error.code(), error.status(), retry),
                (Some(code), Some(status), retried)
            );
        }
    }
}

//! A cache store: somewhere to keep results other than this process's memory.

use std::fmt;
use std::future::Future;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use crate::AnalyzeResult;
use crate::config::CacheOptions;
use crate::device::sha256;
use crate::error::BoxError;

/// What a [`CacheStore`]'s operation returns: a boxed future, so the trait can be used as
/// `dyn CacheStore` without a macro.
pub type CacheFuture<'a, T> = Pin<Box<dyn Future<Output = Result<T, BoxError>> + Send + 'a>>;

/// How long one read or write of a cache store may take, by default.
pub const DEFAULT_CACHE_TIMEOUT: Duration = Duration::from_millis(250);

/// What every key starts with. The version is here, so a later format never reads as this one.
const KEY_PREFIX: &str = "detoxify:v1:";
/// What the key of a request that names a model starts with.
const MODEL_KEY_PREFIX: &str = "detoxify:v3:";
/// How long a result is kept: the memory cache's six hours.
const TTL_SECONDS: u64 = 6 * 60 * 60;

/// Somewhere to keep results other than this process's memory: Redis, a database table,
/// anything that can keep a string under a key for a while. Give one to
/// [`Builder::cache`](crate::Builder::cache) and every process that shares it shares the
/// results. [`cache::RedisStore`](crate::cache::RedisStore) and
/// [`cache::SqlStore`](crate::cache::SqlStore) make one from a connection you already have.
///
/// A store never fails a call: a `get` that fails or is slow is a miss, and a `set` that
/// fails or is slow is dropped (see [`Builder::cache_timeout`](crate::Builder::cache_timeout)
/// and [`Builder::on_cache_error`](crate::Builder::on_cache_error)).
///
/// ```
/// use std::collections::HashMap;
/// use std::sync::Mutex;
/// use detoxify_sh::{CacheFuture, CacheStore};
///
/// #[derive(Default)]
/// struct Shelf(Mutex<HashMap<String, String>>);
///
/// impl CacheStore for Shelf {
///     fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>> {
///         Box::pin(async move { Ok(self.0.lock().unwrap().get(key).cloned()) })
///     }
///
///     fn set<'a>(&'a self, key: &'a str, value: &'a str, _ttl_seconds: u64) -> CacheFuture<'a, ()> {
///         Box::pin(async move {
///             self.0.lock().unwrap().insert(key.to_string(), value.to_string());
///             Ok(())
///         })
///     }
/// }
///
/// let detoxify = detoxify_sh::Detoxify::builder().cache(Shelf::default()).build()?;
/// # Ok::<(), detoxify_sh::BuildError>(())
/// ```
pub trait CacheStore: Send + Sync {
    /// The string kept under `key`, or `None` when there is none.
    fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>>;

    /// Keeps `value` under `key` for `ttl_seconds`.
    fn set<'a>(&'a self, key: &'a str, value: &'a str, ttl_seconds: u64) -> CacheFuture<'a, ()>;
}

impl<S: CacheStore + ?Sized> CacheStore for Arc<S> {
    fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>> {
        (**self).get(key)
    }

    fn set<'a>(&'a self, key: &'a str, value: &'a str, ttl_seconds: u64) -> CacheFuture<'a, ()> {
        (**self).set(key, value, ttl_seconds)
    }
}

/// Which operation of a store failed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CacheOperation {
    /// Reading a result.
    Get,
    /// Keeping a result.
    Set,
}

impl CacheOperation {
    /// `"get"` or `"set"`.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Get => "get",
            Self::Set => "set",
        }
    }
}

impl fmt::Display for CacheOperation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Where a client keeps results: in memory, or in a store. [`Builder::cache`](crate::Builder::cache)
/// takes anything that becomes one, so this type is rarely named: pass it a [`CacheOptions`]
/// or a [`CacheStore`] (by value or in an `Arc`).
#[derive(Clone)]
#[non_exhaustive]
pub enum Cache {
    /// In this process's memory.
    Memory(CacheOptions),
    /// In a store, and not in memory.
    Store(Arc<dyn CacheStore>),
}

impl From<CacheOptions> for Cache {
    fn from(options: CacheOptions) -> Self {
        Self::Memory(options)
    }
}

impl<S: CacheStore + 'static> From<S> for Cache {
    fn from(store: S) -> Self {
        Self::Store(Arc::new(store))
    }
}

impl fmt::Debug for Cache {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Memory(options) => options.fmt(f),
            Self::Store(_) => f.write_str("Store(..)"),
        }
    }
}

/// The key a result is kept under: a hash of the address and the text, never the text itself,
/// so a store holds nothing a person wrote. The same in every Detoxify client, so clients in
/// different languages share one store.
///
/// This is the key of a request that names no model, and is what it was before there were
/// models to name, so results kept then are still found. [`model_cache_key`] is the key of
/// one that names a model.
pub fn cache_key(base_url: &str, text: &str) -> String {
    let base = base_url.trim_end_matches('/');

    hashed(KEY_PREFIX, &format!("{base}\n{text}"))
}

/// The key a result is kept under when the request names a model: a prefix and a hash of its
/// own, so a model's result is never read as another's or as no model's.
pub fn model_cache_key(base_url: &str, model: &str, text: &str) -> String {
    let base = base_url.trim_end_matches('/');

    hashed(MODEL_KEY_PREFIX, &format!("{base}\n{model}\n{text}"))
}

/// A prefix, then the SHA-256 of what is kept, in lower-case hex.
fn hashed(prefix: &str, kept: &str) -> String {
    let digest = sha256(kept.as_bytes());
    let mut key = String::with_capacity(prefix.len() + 64);

    key.push_str(prefix);
    for byte in digest {
        key.push(char::from_digit(u32::from(byte >> 4), 16).expect("a hex digit"));
        key.push(char::from_digit(u32::from(byte & 15), 16).expect("a hex digit"));
    }

    key
}

/// What a store answered, as a result; `None` for anything that is not one. The checks are
/// those made on the API's own answer.
fn decode(value: &str) -> Option<AnalyzeResult> {
    let json: serde_json::Value = serde_json::from_str(value).ok()?;

    serde_json::from_value(json).ok()
}

pub(crate) type ErrorHook =
    Arc<dyn Fn(&(dyn std::error::Error + Send + Sync + 'static), CacheOperation) + Send + Sync>;

/// A store's call went past the time limit.
#[derive(Debug)]
struct TookTooLong(CacheOperation);

impl fmt::Display for TookTooLong {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "The cache store's {} took too long.", self.0)
    }
}

impl std::error::Error for TookTooLong {}

/// A client's store, with the limit on each of its calls and who hears of a failure.
pub(crate) struct StoreCache {
    pub(crate) store: Arc<dyn CacheStore>,
    pub(crate) timeout: Duration,
    pub(crate) on_error: Option<ErrorHook>,
}

impl StoreCache {
    /// The result kept under `key`. A store that fails, is slow or answers anything else has
    /// none.
    pub(crate) async fn get(&self, key: &str) -> Option<AnalyzeResult> {
        self.limited(CacheOperation::Get, self.store.get(key))
            .await
            .flatten()
            .and_then(|value| decode(&value))
    }

    /// Keeps a result, waiting for the store up to the limit, so that the result is there
    /// before the call returns.
    pub(crate) async fn set(&self, key: &str, result: &AnalyzeResult) {
        // The model and the scores the result has under the API's names, compactly: the
        // struct's own fields, in its order.
        let value = serde_json::to_string(result).expect("a result always serializes");

        self.limited(
            CacheOperation::Set,
            self.store.set(key, &value, TTL_SECONDS),
        )
        .await;
    }

    async fn limited<T>(&self, operation: CacheOperation, call: CacheFuture<'_, T>) -> Option<T> {
        match tokio::time::timeout(self.timeout, call).await {
            Ok(Ok(answer)) => Some(answer),
            Ok(Err(error)) => {
                self.report(&*error, operation);
                None
            }
            Err(_) => {
                self.report(&TookTooLong(operation), operation);
                None
            }
        }
    }

    fn report(
        &self,
        error: &(dyn std::error::Error + Send + Sync + 'static),
        operation: CacheOperation,
    ) {
        if let Some(on_error) = &self.on_error {
            // A hook that panics must not fail a call the store itself could not fail.
            let _ = catch_unwind(AssertUnwindSafe(|| on_error(error, operation)));
        }
    }
}

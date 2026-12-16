use crate::store::{CacheFuture, CacheStore};

/// What [`RedisStore`] needs of a Redis client: `GET key`, and `SET key value EX seconds`.
///
/// With the `redis-1` feature, every async connection of the `redis` crate (1.x) is one:
/// `MultiplexedConnection`, `ConnectionManager`, a cluster connection. For another client,
/// or another version of that crate, implement it on a type of your own:
///
/// ```
/// use detoxify_sh::CacheFuture;
/// use detoxify_sh::cache::RedisConnection;
/// # #[derive(Clone)] struct Client;
/// # impl Client {
/// #     async fn get(&self, _: &str) -> Result<Option<String>, std::io::Error> { Ok(None) }
/// #     async fn set_ex(&self, _: &str, _: &str, _: u64) -> Result<(), std::io::Error> { Ok(()) }
/// # }
///
/// struct MyRedis(Client);
///
/// impl RedisConnection for MyRedis {
///     fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>> {
///         Box::pin(async move { Ok(self.0.get(key).await?) })
///     }
///
///     fn set_ex<'a>(&'a self, key: &'a str, value: &'a str, seconds: u64) -> CacheFuture<'a, ()> {
///         Box::pin(async move { Ok(self.0.set_ex(key, value, seconds).await?) })
///     }
/// }
/// ```
pub trait RedisConnection: Send + Sync {
    /// `GET key`: the string, or `None` when there is none.
    fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>>;

    /// `SET key value EX seconds` (or `SETEX`).
    fn set_ex<'a>(&'a self, key: &'a str, value: &'a str, seconds: u64) -> CacheFuture<'a, ()>;
}

/// Keeps results in Redis, or anything that speaks its protocol (Valkey, KeyDB, Dragonfly),
/// through a connection you have already made.
///
/// ```
/// # use detoxify_sh::cache::{RedisConnection, RedisStore};
/// # fn run(redis: impl RedisConnection + 'static) -> Result<(), detoxify_sh::BuildError> {
/// let detoxify = detoxify_sh::Detoxify::builder()
///     .cache(RedisStore::new(redis))
///     .build()?;
/// # Ok(())
/// # }
/// ```
#[derive(Debug, Clone)]
pub struct RedisStore<C> {
    connection: C,
    ttl_seconds: Option<u64>,
}

impl<C: RedisConnection> RedisStore<C> {
    /// A store on this connection.
    pub fn new(connection: C) -> Self {
        Self {
            connection,
            ttl_seconds: None,
        }
    }

    /// How long a result is kept, in seconds, in place of the client's six hours. Redis keeps
    /// nothing for less than a second, so 0 is taken as 1.
    #[must_use]
    pub fn ttl_seconds(mut self, seconds: u64) -> Self {
        self.ttl_seconds = Some(seconds.max(1));
        self
    }
}

impl<C: RedisConnection> CacheStore for RedisStore<C> {
    fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>> {
        self.connection.get(key)
    }

    fn set<'a>(&'a self, key: &'a str, value: &'a str, ttl_seconds: u64) -> CacheFuture<'a, ()> {
        self.connection
            .set_ex(key, value, self.ttl_seconds.unwrap_or(ttl_seconds))
    }
}

/// Every async connection of the `redis` crate. Each is a handle made to be cloned, and a
/// command needs one of its own to write to.
#[cfg(feature = "redis-1")]
#[cfg_attr(docsrs, doc(cfg(feature = "redis-1")))]
impl<C> RedisConnection for C
where
    C: ::redis::aio::ConnectionLike + Clone + Send + Sync,
{
    fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>> {
        Box::pin(async move {
            let mut connection = self.clone();

            Ok(::redis::cmd("GET")
                .arg(key)
                .query_async(&mut connection)
                .await?)
        })
    }

    fn set_ex<'a>(&'a self, key: &'a str, value: &'a str, seconds: u64) -> CacheFuture<'a, ()> {
        Box::pin(async move {
            let mut connection = self.clone();

            Ok(::redis::cmd("SET")
                .arg(key)
                .arg(value)
                .arg("EX")
                .arg(seconds)
                .query_async(&mut connection)
                .await?)
        })
    }
}

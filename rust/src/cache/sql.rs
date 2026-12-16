use std::fmt;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::error::BoxError;
use crate::store::{CacheFuture, CacheStore};

/// The table a [`SqlStore`] uses unless told another.
pub const DEFAULT_TABLE: &str = "detoxify_cache";

/// Which SQL a database speaks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SqlDialect {
    /// PostgreSQL.
    Postgres,
    /// MySQL, and MariaDB too.
    MySql,
    /// SQLite.
    Sqlite,
}

/// A value bound to a statement.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SqlValue<'a> {
    /// A key or a value.
    Text(&'a str),
    /// A time, in seconds since 1970.
    Int(i64),
}

/// What [`SqlStore`] needs of a database connection or pool: one way to run a statement.
///
/// With the `sqlx-0_8` feature, a pool of the `sqlx` crate (0.8) is one, for any of its
/// databases. For another driver, or another version of that crate, implement it on a type
/// of your own:
///
/// ```
/// use detoxify_sh::CacheFuture;
/// use detoxify_sh::cache::{SqlExecutor, SqlValue};
/// # struct Pool;
/// # struct Statement;
/// # impl Pool { fn statement(&self, _: &str) -> Statement { Statement } }
/// # impl Statement {
/// #     fn bind<T>(self, _: T) -> Self { self }
/// #     async fn first_column(self) -> Result<Option<String>, std::io::Error> { Ok(None) }
/// # }
///
/// struct MyDatabase(Pool);
///
/// impl SqlExecutor for MyDatabase {
///     fn run<'a>(&'a self, sql: &'a str, values: &'a [SqlValue<'a>]) -> CacheFuture<'a, Option<String>> {
///         Box::pin(async move {
///             let mut statement = self.0.statement(sql);
///
///             for value in values {
///                 statement = match *value {
///                     SqlValue::Text(text) => statement.bind(text),
///                     SqlValue::Int(number) => statement.bind(number),
///                 };
///             }
///
///             Ok(statement.first_column().await?)
///         })
///     }
/// }
/// ```
pub trait SqlExecutor: Send + Sync {
    /// Runs one statement with its values bound in order, and answers the first column of
    /// its first row: a string, or `None` when it returned no row (as every statement but
    /// the read does).
    fn run<'a>(
        &'a self,
        sql: &'a str,
        values: &'a [SqlValue<'a>],
    ) -> CacheFuture<'a, Option<String>>;
}

/// A table name that is not a plain name: letters, digits and underscores, not starting with
/// a digit. The name goes into the statements as written, so nothing else is taken.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InvalidTableName;

impl fmt::Display for InvalidTableName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("table must be letters, digits and underscores, not starting with a digit.")
    }
}

impl std::error::Error for InvalidTableName {}

/// The statements a [`SqlStore`] sends, for a migration or a look at what it does. Values
/// are `?` in order, or `$1`… for PostgreSQL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SqlStatements {
    /// Creates the table if it is not there.
    pub create_table: String,
    /// Reads a value. Binds the key, then now.
    pub get: String,
    /// Keeps a value. Binds the key, the value, then when it expires.
    pub set: String,
    /// Deletes the rows past their time. Binds now.
    pub purge: String,
}

impl SqlStatements {
    /// The statements for a dialect and a table ([`DEFAULT_TABLE`] is the usual one).
    pub fn new(dialect: SqlDialect, table: &str) -> Result<Self, InvalidTableName> {
        let plain = table
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_');

        if !plain || table.is_empty() || table.as_bytes()[0].is_ascii_digit() {
            return Err(InvalidTableName);
        }
        let upsert = match dialect {
            SqlDialect::Postgres => {
                "ON CONFLICT (cache_key) DO UPDATE SET cache_value = EXCLUDED.cache_value, \
                 expires_at = EXCLUDED.expires_at"
            }
            SqlDialect::MySql => {
                "ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value), \
                 expires_at = VALUES(expires_at)"
            }
            SqlDialect::Sqlite => {
                "ON CONFLICT (cache_key) DO UPDATE SET cache_value = excluded.cache_value, \
                 expires_at = excluded.expires_at"
            }
        };
        // PostgreSQL numbers its values; the others take them in order.
        let numbered = |sql: String| {
            if dialect != SqlDialect::Postgres {
                return sql;
            }
            let mut parts = sql.split('?');
            let mut numbered = parts.next().unwrap_or_default().to_string();

            for (index, part) in parts.enumerate() {
                numbered.push_str(&format!("${}{part}", index + 1));
            }

            numbered
        };

        Ok(Self {
            create_table: format!(
                "CREATE TABLE IF NOT EXISTS {table} (cache_key VARCHAR(80) PRIMARY KEY, \
                 cache_value TEXT NOT NULL, expires_at BIGINT NOT NULL)"
            ),
            get: numbered(format!(
                "SELECT cache_value FROM {table} WHERE cache_key = ? AND expires_at > ?"
            )),
            set: numbered(format!(
                "INSERT INTO {table} (cache_key, cache_value, expires_at) VALUES (?, ?, ?) {upsert}"
            )),
            purge: numbered(format!("DELETE FROM {table} WHERE expires_at <= ?")),
        })
    }
}

/// Keeps results in a table of your PostgreSQL, MariaDB, MySQL or SQLite database, through a
/// connection or pool you already have. It never creates the table unasked: call
/// [`create_table`](Self::create_table) once, or put
/// [`statements().create_table`](Self::statements) in a migration.
///
/// ```
/// # use detoxify_sh::cache::{SqlDialect, SqlExecutor, SqlStore};
/// # async fn run(pool: impl SqlExecutor + Clone + 'static) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
/// let cache = SqlStore::new(pool, SqlDialect::Postgres);
///
/// cache.create_table().await?;
/// let detoxify = detoxify_sh::Detoxify::builder().cache(cache.clone()).build()?;
/// # Ok(())
/// # }
/// ```
#[derive(Clone)]
pub struct SqlStore<E> {
    executor: E,
    dialect: SqlDialect,
    statements: SqlStatements,
    ttl_seconds: Option<u64>,
    now: Arc<dyn Fn() -> i64 + Send + Sync>,
}

impl<E: SqlExecutor> SqlStore<E> {
    /// A store on this connection or pool, in the table [`DEFAULT_TABLE`].
    pub fn new(executor: E, dialect: SqlDialect) -> Self {
        Self {
            executor,
            dialect,
            statements: SqlStatements::new(dialect, DEFAULT_TABLE)
                .expect("the default table's name is a plain one"),
            ttl_seconds: None,
            now: Arc::new(|| {
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map_or(0, |since| since.as_secs() as i64)
            }),
        }
    }

    /// Another table: letters, digits and underscores, not starting with a digit.
    pub fn table(mut self, table: &str) -> Result<Self, InvalidTableName> {
        self.statements = SqlStatements::new(self.dialect, table)?;
        Ok(self)
    }

    /// How long a result is kept, in seconds, in place of the client's six hours.
    #[must_use]
    pub fn ttl_seconds(mut self, seconds: u64) -> Self {
        self.ttl_seconds = Some(seconds);
        self
    }

    /// Seconds since 1970. For tests; the default is the system's clock.
    #[doc(hidden)]
    #[must_use]
    pub fn clock(mut self, now: impl Fn() -> i64 + Send + Sync + 'static) -> Self {
        self.now = Arc::new(now);
        self
    }

    /// The statements this store sends.
    pub fn statements(&self) -> &SqlStatements {
        &self.statements
    }

    /// Creates the table if it is not there. Never called for you.
    pub async fn create_table(&self) -> Result<(), BoxError> {
        self.executor
            .run(&self.statements.create_table, &[])
            .await
            .map(drop)
    }

    /// Deletes the rows past their time. They are never read, so this only saves space: call
    /// it from a scheduled job.
    pub async fn purge_expired(&self) -> Result<(), BoxError> {
        self.executor
            .run(&self.statements.purge, &[SqlValue::Int((self.now)())])
            .await
            .map(drop)
    }
}

impl<E: SqlExecutor> CacheStore for SqlStore<E> {
    fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>> {
        Box::pin(async move {
            let values = [SqlValue::Text(key), SqlValue::Int((self.now)())];

            self.executor.run(&self.statements.get, &values).await
        })
    }

    fn set<'a>(&'a self, key: &'a str, value: &'a str, ttl_seconds: u64) -> CacheFuture<'a, ()> {
        Box::pin(async move {
            let ttl = self.ttl_seconds.unwrap_or(ttl_seconds);
            let expires = (self.now)().saturating_add(i64::try_from(ttl).unwrap_or(i64::MAX));
            let values = [
                SqlValue::Text(key),
                SqlValue::Text(value),
                SqlValue::Int(expires),
            ];

            self.executor
                .run(&self.statements.set, &values)
                .await
                .map(drop)
        })
    }
}

impl<E> fmt::Debug for SqlStore<E> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SqlStore")
            .field("dialect", &self.dialect)
            .field("statements", &self.statements)
            .field("ttl_seconds", &self.ttl_seconds)
            .finish_non_exhaustive()
    }
}

/// A pool of the `sqlx` crate, for whichever of its databases it is a pool of. This crate
/// turns on none of `sqlx`'s drivers: yours does.
#[cfg(feature = "sqlx-0_8")]
#[cfg_attr(docsrs, doc(cfg(feature = "sqlx-0_8")))]
impl<DB> SqlExecutor for ::sqlx::Pool<DB>
where
    DB: ::sqlx::Database,
    for<'c> &'c mut DB::Connection: ::sqlx::Executor<'c, Database = DB>,
    for<'q> DB::Arguments<'q>: ::sqlx::IntoArguments<'q, DB>,
    for<'q> &'q str: ::sqlx::Encode<'q, DB> + ::sqlx::Type<DB>,
    for<'q> i64: ::sqlx::Encode<'q, DB> + ::sqlx::Type<DB>,
    for<'r> String: ::sqlx::Decode<'r, DB> + ::sqlx::Type<DB>,
    usize: ::sqlx::ColumnIndex<DB::Row>,
{
    fn run<'a>(
        &'a self,
        sql: &'a str,
        values: &'a [SqlValue<'a>],
    ) -> CacheFuture<'a, Option<String>> {
        use ::sqlx::Row;

        Box::pin(async move {
            let mut query = ::sqlx::query(sql);

            for value in values {
                query = match *value {
                    SqlValue::Text(text) => query.bind(text),
                    SqlValue::Int(number) => query.bind(number),
                };
            }
            let row = query.fetch_optional(self).await?;

            Ok(row.map(|row| row.try_get(0)).transpose()?)
        })
    }
}

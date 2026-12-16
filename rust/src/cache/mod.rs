//! Cache stores made from a connection you already have: [`RedisStore`] for Redis and what
//! speaks its protocol, [`SqlStore`] for PostgreSQL, MariaDB, MySQL and SQLite. Give either
//! to [`Builder::cache`](crate::Builder::cache).
//!
//! Each works through a small trait ([`RedisConnection`], [`SqlExecutor`]) that a few lines
//! implement for any driver. The `redis` and `sqlx-0_8` features implement them for those crates'
//! own connections; without them this crate depends on no driver.

mod redis;
mod sql;

pub use self::redis::{RedisConnection, RedisStore};
pub use self::sql::{
    DEFAULT_TABLE, InvalidTableName, SqlDialect, SqlExecutor, SqlStatements, SqlStore, SqlValue,
};

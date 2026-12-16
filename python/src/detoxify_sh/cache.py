"""Cache stores made from a connection you already have: Redis, or a table in a database.

    from detoxify_sh.cache import RedisStore, SQLStore

    Detoxify(cache=RedisStore(redis.Redis.from_url(url)))
    Detoxify(cache=SQLStore(connection, dialect="postgres"))

This package depends on no driver; it calls yours.
"""

from __future__ import annotations

import re
import threading
import time
from collections.abc import Mapping
from dataclasses import dataclass
from typing import Any, Callable, Literal

from ._store import checked_ttl

__all__ = [
    "DEFAULT_CACHE_TABLE",
    "AsyncRedisStore",
    "ParamStyle",
    "RedisStore",
    "SQLDialect",
    "SQLStatements",
    "SQLStore",
    "sql_statements",
]

#: ``"mysql"`` is MariaDB too.
SQLDialect = Literal["postgres", "mysql", "sqlite"]
#: How the driver marks a value, as its module's ``paramstyle`` says: ``?``, ``%s`` or ``:1``.
ParamStyle = Literal["qmark", "format", "pyformat", "numeric"]

DEFAULT_CACHE_TABLE = "detoxify_cache"

_UPSERT = {
    "postgres": "ON CONFLICT (cache_key) DO UPDATE SET cache_value = EXCLUDED.cache_value, expires_at = EXCLUDED.expires_at",
    "mysql": "ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value), expires_at = VALUES(expires_at)",
    "sqlite": "ON CONFLICT (cache_key) DO UPDATE SET cache_value = excluded.cache_value, expires_at = excluded.expires_at",
}


def _text(value: object) -> str | None:
    """What a driver answered, as a str: some give bytes."""
    if isinstance(value, (bytes, bytearray)):
        return bytes(value).decode("utf-8")

    return value if isinstance(value, str) else None


def _needs(client: object, what: str) -> None:
    if not (callable(getattr(client, "get", None)) and callable(getattr(client, "set", None))):
        raise TypeError(f"{what} needs a Redis client with get and set.")


class RedisStore:
    """Keeps results in Redis, or anything that speaks its protocol (Valkey, KeyDB, Dragonfly).

    ``client`` is a ``redis.Redis`` (or ``RedisCluster``) you have already made. Use
    ``AsyncRedisStore`` with ``redis.asyncio``. ``ttl_seconds`` is how long a result is
    kept, in place of the client's six hours.
    """

    def __init__(self, client: Any, *, ttl_seconds: int | None = None) -> None:
        _needs(client, "RedisStore")
        self._client = client
        self._ttl = checked_ttl(ttl_seconds)

    def get(self, key: str) -> str | None:
        return _text(self._client.get(key))

    def set(self, key: str, value: str, ttl_seconds: int) -> None:
        self._client.set(key, value, ex=self._ttl or ttl_seconds)


class AsyncRedisStore:
    """``RedisStore`` for ``AsyncDetoxify``: ``client`` is a ``redis.asyncio.Redis``."""

    def __init__(self, client: Any, *, ttl_seconds: int | None = None) -> None:
        _needs(client, "AsyncRedisStore")
        self._client = client
        self._ttl = checked_ttl(ttl_seconds)

    async def get(self, key: str) -> str | None:
        return _text(await self._client.get(key))

    async def set(self, key: str, value: str, ttl_seconds: int) -> None:
        await self._client.set(key, value, ex=self._ttl or ttl_seconds)


@dataclass(frozen=True)
class SQLStatements:
    """The statements a ``SQLStore`` sends, for a migration or a look at what it does."""

    create_table: str
    #: Takes the key and the time now, in seconds since 1970.
    get: str
    #: Takes the key, the value and the time it expires.
    set: str
    #: Takes the time now.
    purge: str


def sql_statements(
    dialect: SQLDialect, *, table: str = DEFAULT_CACHE_TABLE, paramstyle: ParamStyle | None = None
) -> SQLStatements:
    """The statements for a dialect and a table, with values marked as the driver needs.

    ``paramstyle`` is the driver module's own ``paramstyle``. Left out, it is ``"qmark"``
    (``?``) for SQLite and ``"format"`` (``%s``) for the others, which is what sqlite3,
    psycopg, psycopg2, mysqlclient, PyMySQL and mariadb take.
    """
    upsert = _UPSERT.get(dialect)
    if upsert is None:
        raise ValueError('dialect must be "postgres", "mysql" or "sqlite".')
    # The name goes into the statement as written, so it may be nothing but a plain name.
    if not isinstance(table, str) or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", table):
        raise ValueError("table must be letters, digits and underscores, not starting with a digit.")
    if paramstyle is None:
        paramstyle = "qmark" if dialect == "sqlite" else "format"
    if paramstyle not in ("qmark", "format", "pyformat", "numeric"):
        raise ValueError('paramstyle must be "qmark", "format", "pyformat" or "numeric".')

    def marked(sql: str) -> str:
        if paramstyle == "qmark":
            return sql
        if paramstyle == "numeric":
            parts = sql.split("?")
            return "".join(f"{part}:{index}" for index, part in enumerate(parts[:-1], 1)) + parts[-1]

        return sql.replace("?", "%s")

    return SQLStatements(
        create_table=f"CREATE TABLE IF NOT EXISTS {table} (cache_key VARCHAR(80) PRIMARY KEY, "
        "cache_value TEXT NOT NULL, expires_at BIGINT NOT NULL)",
        get=marked(f"SELECT cache_value FROM {table} WHERE cache_key = ? AND expires_at > ?"),
        set=marked(f"INSERT INTO {table} (cache_key, cache_value, expires_at) VALUES (?, ?, ?) {upsert}"),
        purge=marked(f"DELETE FROM {table} WHERE expires_at <= ?"),
    )


class SQLStore:
    """Keeps results in a table of your PostgreSQL, MariaDB, MySQL or SQLite database.

        cache = SQLStore(connection, dialect="postgres")
        cache.create_table()  # once, or put cache.statements.create_table in a migration
        Detoxify(cache=cache)

    ``connection`` is a DB-API connection (psycopg, psycopg2, sqlite3, mysqlclient, PyMySQL,
    mariadb) that the store has to itself: it commits after each statement unless the
    connection is in autocommit, and uses it from one thread at a time. For a pool, give a
    function instead, called for each statement: it returns a connection, or a context
    manager that gives one and takes it back (psycopg_pool's ``pool.connection``).

    ``table`` names the table (letters, digits and underscores). ``ttl_seconds`` is how long
    a result is kept, in place of the client's six hours. ``paramstyle`` is as in
    ``sql_statements``. ``clock`` is for tests: seconds since 1970.

    The table is never created for you, and rows past their time are never read:
    ``purge_expired()``, from a scheduled job, deletes them to save space.
    """

    def __init__(
        self,
        connection: Any,
        *,
        dialect: SQLDialect,
        table: str = DEFAULT_CACHE_TABLE,
        ttl_seconds: int | None = None,
        paramstyle: ParamStyle | None = None,
        clock: Callable[[], float] = time.time,
    ) -> None:
        #: The statements this store sends.
        self.statements = sql_statements(dialect, table=table, paramstyle=paramstyle)
        # One connection carries one statement at a time, and not every driver sees to that.
        # A function's connections are its own to share out.
        self._lock: threading.Lock | None = None
        if callable(getattr(connection, "cursor", None)):
            self._connect: Callable[[], Any] = lambda: connection
            self._lock = threading.Lock()
        elif callable(connection):
            self._connect = connection
        else:
            raise TypeError("SQLStore needs a DB-API connection, or a function that returns one.")
        self._ttl = checked_ttl(ttl_seconds)
        self._clock = clock

    def get(self, key: str) -> str | None:
        row = self._run(self.statements.get, (key, int(self._clock())), read=True)
        if row is None:
            return None

        return _text(row["cache_value"] if isinstance(row, Mapping) else row[0])

    def set(self, key: str, value: str, ttl_seconds: int) -> None:
        expires_at = int(self._clock()) + (self._ttl or ttl_seconds)
        self._run(self.statements.set, (key, value, expires_at))

    def purge_expired(self) -> None:
        """Deletes the rows past their time. They are never read; this only saves space."""
        self._run(self.statements.purge, (int(self._clock()),))

    def create_table(self) -> None:
        """Creates the table if it is not there. Never called for you."""
        self._run(self.statements.create_table, ())

    def _run(self, sql: str, values: tuple[object, ...], read: bool = False) -> Any:
        if self._lock is not None:
            with self._lock:
                return self._execute(self._connect(), sql, values, read)
        given = self._connect()
        if callable(getattr(given, "cursor", None)):
            return self._execute(given, sql, values, read)
        # Not a connection: a pool's context manager, which gives one and takes it back.
        with given as connection:
            return self._execute(connection, sql, values, read)

    @staticmethod
    def _execute(connection: Any, sql: str, values: tuple[object, ...], read: bool) -> Any:
        try:
            cursor = connection.cursor()
            try:
                cursor.execute(sql, values)
                row = cursor.fetchone() if read else None
            finally:
                cursor.close()
            # After a read too: left open, its transaction would sit idle until the next call.
            if getattr(connection, "autocommit", None) is not True:
                connection.commit()
        except Exception:
            # PostgreSQL refuses everything on a connection after an error until this.
            try:
                connection.rollback()
            except Exception:
                pass
            raise

        return row

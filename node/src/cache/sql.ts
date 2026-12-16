import type { CacheStore } from "../store.js";

/** `mysql` is MariaDB too. */
export type SqlDialect = "postgres" | "mysql" | "sqlite";

/** A connection or pool with `query(sql, values)`: `pg`, `mysql2/promise`, `mariadb`. */
export interface Queryable {
  query(sql: string, values: unknown[]): unknown;
}

/** A database with `prepare(sql)`: `node:sqlite`, `better-sqlite3`. */
export interface Preparable {
  prepare(sql: string): unknown;
}

export interface SqlStoreOptions {
  dialect: SqlDialect;
  /** The table's name: letters, digits and underscores. Default `detoxify_cache`. */
  table?: string;
  /** How long a result is kept, in seconds, in place of the client's six hours. */
  ttlSeconds?: number;
  /** Seconds since 1970. For tests; the default is the clock. */
  now?: () => number;
}

export interface SqlStore extends CacheStore {
  /** Deletes the rows past their time. They are never read; this only saves space. */
  purgeExpired(): Promise<void>;
  /** Creates the table if it is not there. Never called for you. */
  createTable(): Promise<void>;
}

export interface SqlStatements {
  createTable: string;
  get: string;
  set: string;
  purge: string;
}

export const DEFAULT_CACHE_TABLE = "detoxify_cache";

const UPSERT: Record<SqlDialect, string> = {
  postgres:
    "ON CONFLICT (cache_key) DO UPDATE SET cache_value = EXCLUDED.cache_value, expires_at = EXCLUDED.expires_at",
  mysql:
    "ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value), expires_at = VALUES(expires_at)",
  sqlite:
    "ON CONFLICT (cache_key) DO UPDATE SET cache_value = excluded.cache_value, expires_at = excluded.expires_at",
};

/**
 * The statements the store sends, for a migration or a look at what it does. Values are `?`
 * in order, or `$1`… for PostgreSQL.
 */
export function sqlStatements(options: Pick<SqlStoreOptions, "dialect" | "table">): SqlStatements {
  const table = options.table ?? DEFAULT_CACHE_TABLE;
  const upsert = UPSERT[options.dialect];

  if (!upsert) throw new TypeError('dialect must be "postgres", "mysql" or "sqlite".');
  // The name goes into the statement as written, so it may be nothing but a plain name.
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(table)) {
    throw new TypeError(
      "table must be letters, digits and underscores, not starting with a digit.",
    );
  }
  const numbered = (sql: string): string => {
    let index = 0;

    return options.dialect === "postgres" ? sql.replace(/\?/g, () => `$${++index}`) : sql;
  };

  return {
    createTable: `CREATE TABLE IF NOT EXISTS ${table} (cache_key VARCHAR(80) PRIMARY KEY, cache_value TEXT NOT NULL, expires_at BIGINT NOT NULL)`,
    get: numbered(`SELECT cache_value FROM ${table} WHERE cache_key = ? AND expires_at > ?`),
    set: numbered(
      `INSERT INTO ${table} (cache_key, cache_value, expires_at) VALUES (?, ?, ?) ${upsert}`,
    ),
    purge: numbered(`DELETE FROM ${table} WHERE expires_at <= ?`),
  };
}

/**
 * Keeps results in a table of your PostgreSQL, MariaDB, MySQL or SQLite database, through a
 * connection or pool you already have:
 *
 *     const cache = sqlStore(pool, { dialect: "postgres" });
 *     await cache.createTable(); // once, or run sqlStatements(...).createTable in a migration
 *     new Detoxify({ cache })
 *
 * This package does not depend on a database driver; it calls yours.
 */
export function sqlStore(db: Queryable | Preparable, options: SqlStoreOptions): SqlStore {
  const sql = sqlStatements(options);
  const run = runner(db);
  const now = options.now ?? (() => Math.floor(Date.now() / 1000));
  const fixed = options.ttlSeconds;

  if (fixed !== undefined && (!Number.isInteger(fixed) || fixed < 1)) {
    throw new RangeError("ttlSeconds must be a whole number of seconds, 1 or more.");
  }

  return {
    async get(key) {
      const row = await run(sql.get, [key, now()], true);
      const value = (row as { cache_value?: unknown } | undefined)?.cache_value;

      return typeof value === "string" ? value : null;
    },
    async set(key, value, ttlSeconds) {
      await run(sql.set, [key, value, now() + (fixed ?? ttlSeconds)], false);
    },
    async purgeExpired() {
      await run(sql.purge, [now()], false);
    },
    async createTable() {
      await run(sql.createTable, [], false);
    },
  };
}

interface Statement {
  get(...values: unknown[]): unknown;
  run(...values: unknown[]): unknown;
}

/** One way to run a statement and read its first row, whatever the driver's shape. */
function runner(
  db: Queryable | Preparable,
): (sql: string, values: unknown[], read: boolean) => Promise<unknown> {
  if (typeof (db as Queryable | null)?.query === "function") {
    const queryable = db as Queryable;

    return async (sql, values) => {
      const answer = await queryable.query(sql, values);

      // pg answers { rows }, mysql2 [rows, fields], mariadb the rows themselves.
      if (Array.isArray(answer)) return Array.isArray(answer[0]) ? answer[0][0] : answer[0];

      return (answer as { rows?: unknown[] } | undefined)?.rows?.[0];
    };
  }
  if (typeof (db as Preparable | null)?.prepare === "function") {
    const preparable = db as Preparable;

    return async (sql, values, read) => {
      const statement = preparable.prepare(sql) as Statement;

      return read ? statement.get(...values) : void statement.run(...values);
    };
  }
  throw new TypeError("sqlStore needs a connection with query(sql, values) or prepare(sql).");
}

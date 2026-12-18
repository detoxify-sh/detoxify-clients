import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import { redisStore } from "./cache/redis.js";
import { sqlStatements, sqlStore, type SqlDialect } from "./cache/sql.js";
import {
  CACHE_KEY_PREFIX,
  DEFAULT_CACHE_TIMEOUT_MS,
  DEFAULT_CACHE_TTL_SECONDS,
  Detoxify,
  cacheKey,
  type AnalyzeResult,
  type CacheStore,
} from "./index.js";
import { decodeResult, encodeResult } from "./store.js";

/** What every client's store must do; shared by all of them. */
const spec = JSON.parse(
  readFileSync(new URL("../../conformance/cache.json", import.meta.url), "utf8"),
) as {
  keyPrefix: string;
  ttlSeconds: number;
  timeoutMs: number;
  /** An example without a model is a request that names none. */
  keys: { baseUrl: string; model?: string; text: string; key: string }[];
  values: { value: string; result: AnalyzeResult }[];
  invalidValues: string[];
  sql: {
    table: string;
    dialects: SqlDialect[];
    createTable: string;
    get: string;
    set: Record<SqlDialect, string>;
    purge: string;
  };
};

const scores = {
  toxicity: 0.1,
  severe_toxicity: 0.1,
  obscene: 0.1,
  threat: 0.1,
  insult: 0.1,
  identity_attack: 0.1,
};
const stored = JSON.stringify({ model: "original", scores });

/** A fetch that answers every call with the same result, and counts the texts it was sent. */
function recording() {
  const texts: string[] = [];
  const fetch = async (_: unknown, init?: RequestInit) => {
    texts.push((JSON.parse(init!.body as string) as { text: string }).text);

    return new Response(stored, { status: 200 });
  };

  return { fetch, texts };
}

/** A store in a Map that records what it was asked. */
function memoryStore() {
  const entries = new Map<string, string>();
  const calls: unknown[][] = [];
  const store: CacheStore = {
    get(key) {
      calls.push(["get", key]);

      return entries.get(key);
    },
    set(key, value, ttlSeconds) {
      calls.push(["set", key, value, ttlSeconds]);
      entries.set(key, value);
    },
  };

  return { store, entries, calls };
}

describe("the shared cache format", () => {
  it("has this client's constants", () => {
    expect(CACHE_KEY_PREFIX).toBe(spec.keyPrefix);
    expect(DEFAULT_CACHE_TTL_SECONDS).toBe(spec.ttlSeconds);
    expect(DEFAULT_CACHE_TIMEOUT_MS).toBe(spec.timeoutMs);
  });

  it("derives every example key", async () => {
    expect(spec.keys.some((example) => example.model !== undefined)).toBe(true);
    for (const { baseUrl, model, text, key } of spec.keys) {
      expect(key.startsWith(spec.keyPrefix), text).toBe(true);
      expect(await cacheKey(baseUrl, text, model), text).toBe(key);
      expect(await cacheKey(`${baseUrl}/`, text, model), text).toBe(key);
    }
  });

  it("has one key for no model and for the default model named", async () => {
    expect(await cacheKey("https://api.example.test", "hello", "original")).toBe(
      await cacheKey("https://api.example.test", "hello"),
    );
    expect(await cacheKey("https://api.example.test", "hello", "textdetox")).not.toBe(
      await cacheKey("https://api.example.test", "hello"),
    );
  });

  it("reads an answer of the default model with toxicity alone", () => {
    expect(decodeResult('{"model":"original","scores":{"toxicity":0.4}}')).toEqual({
      model: "original",
      scores: { toxicity: 0.4 },
    });
  });

  it("reads every example value, and its own writing of it", () => {
    for (const example of spec.values) {
      expect(decodeResult(example.value)).toEqual(example.result);
      expect(decodeResult(encodeResult(example.result))).toEqual(example.result);
    }
    expect(encodeResult(spec.values[0]!.result)).toBe(spec.values[0]!.value);
  });

  it("reads every invalid value as nothing", () => {
    for (const value of spec.invalidValues) expect(decodeResult(value), value).toBeNull();
    expect(decodeResult(undefined)).toBeNull();
    expect(decodeResult(7)).toBeNull();
  });
});

describe("a cache store", () => {
  it("is used in place of memory, under the shared key, for six hours", async () => {
    const { fetch, texts } = recording();
    const { store, calls } = memoryStore();
    const key = await cacheKey("https://api.example.test", "hi");

    const first = await new Detoxify({ fetch, cache: store, baseUrl: "https://api.example.test/" }) //
      .analyze("hi");
    // Another client, as another process would be: the store is all they share.
    const second = await new Detoxify({ fetch, cache: store, baseUrl: "https://api.example.test" }) //
      .analyze("hi");

    expect(second).toEqual(first);
    expect(texts).toEqual(["hi"]);
    expect(calls).toEqual([
      ["get", key],
      ["set", key, stored, spec.ttlSeconds],
      ["get", key],
    ]);
  });

  it("never holds the text", async () => {
    const { fetch } = recording();
    const { store, entries } = memoryStore();

    await new Detoxify({ fetch, cache: store }).analyze("a secret thing somebody wrote");
    expect(JSON.stringify([...entries])).not.toContain("secret");
  });

  it("keeps each address's results apart", async () => {
    const { fetch, texts } = recording();
    const { store } = memoryStore();

    await new Detoxify({ fetch, cache: store, baseUrl: "https://one.example.test" }).analyze("hi");
    await new Detoxify({ fetch, cache: store, baseUrl: "https://two.example.test" }).analyze("hi");
    expect(texts).toEqual(["hi", "hi"]);
  });

  it("keeps each model's results under keys of their own, and no model's with the default's", async () => {
    const { store, entries } = memoryStore();
    const bodies: unknown[] = [];
    const fetch = async (_: unknown, init?: RequestInit) => {
      const body = JSON.parse(init!.body as string) as { model?: string };

      bodies.push(body);

      return new Response(
        body.model === "textdetox"
          ? JSON.stringify({ model: "textdetox", scores: { toxicity: 0.9 } })
          : stored,
        { status: 200 },
      );
    };
    const client = new Detoxify({ baseUrl: "https://api.example.test", cache: store, fetch });

    expect((await client.analyze("hello")).model).toBe("original");
    expect(await client.analyze("hello", { model: "textdetox" })).toEqual({
      model: "textdetox",
      scores: { toxicity: 0.9 },
    });
    // Each again: answered by the store, one entry each. The default named is no model named.
    await client.analyze("hello");
    expect(await client.analyze("hello", { model: "original" })).toEqual({
      model: "original",
      scores,
    });
    expect((await client.analyze("hello", { model: "textdetox" })).scores).toEqual({
      toxicity: 0.9,
    });

    expect(bodies).toEqual([{ text: "hello" }, { model: "textdetox", text: "hello" }]);
    expect([...entries]).toEqual([
      [await cacheKey("https://api.example.test", "hello"), stored],
      [
        await cacheKey("https://api.example.test", "hello", "textdetox"),
        '{"model":"textdetox","scores":{"toxicity":0.9}}',
      ],
    ]);
    expect([...entries.keys()].map((key) => key.slice(0, 12))).toEqual([
      spec.keyPrefix,
      spec.keyPrefix,
    ]);
  });

  it("keeps each segment of a long text under its own key", async () => {
    const { fetch, texts } = recording();
    const { store, entries } = memoryStore();
    const long = `${"a".repeat(9_000)}. ${"b".repeat(9_000)}.`;

    await new Detoxify({ fetch, cache: store }).analyze(long);
    await new Detoxify({ fetch, cache: store }).analyze(long);
    expect(texts).toHaveLength(2);
    expect(entries.size).toBe(2);
  });

  it("does not keep an error", async () => {
    const { store, calls } = memoryStore();
    const fetch = async () =>
      new Response(JSON.stringify({ error: { code: "invalid_request", message: "No." } }), {
        status: 400,
      });

    await expect(new Detoxify({ fetch, cache: store }).analyze("hi")).rejects.toThrow();
    expect(calls.map(([operation]) => operation)).toEqual(["get"]);
  });

  it("treats a value that is not a result as a miss, and replaces it", async () => {
    for (const value of spec.invalidValues) {
      const { fetch, texts } = recording();
      const { store, entries } = memoryStore();
      const key = await cacheKey("https://api.detoxify.sh", "hi");

      entries.set(key, value);
      expect(await new Detoxify({ fetch, cache: store }).analyze("hi")).toEqual({
        model: "original",
        scores,
      });
      expect(texts, value).toEqual(["hi"]);
      expect(entries.get(key)).toBe(stored);
    }
  });

  it("that throws or rejects never fails a call, and is reported", async () => {
    const failures: CacheStore[] = [
      {
        get: () => {
          throw new Error("down");
        },
        set: () => {
          throw new Error("down");
        },
      },
      {
        get: () => Promise.reject(new Error("down")),
        set: () => Promise.reject(new Error("down")),
      },
    ];

    for (const cache of failures) {
      const { fetch, texts } = recording();
      const reported: string[] = [];
      const client = new Detoxify({
        fetch,
        cache,
        onCacheError: (error, operation) =>
          reported.push(`${operation}: ${(error as Error).message}`),
      });

      expect((await client.analyze("hi")).model).toBe("original");
      expect(texts).toEqual(["hi"]);
      expect(reported).toEqual(["get: down", "set: down"]);
    }
  });

  it("that never answers is given up on after the time limit", async () => {
    const { fetch, texts } = recording();
    const reported: string[] = [];
    const never = new Promise<never>(() => {});
    const client = new Detoxify({
      fetch,
      cache: { get: () => never, set: () => never },
      cacheTimeoutMs: 20,
      onCacheError: (_, operation) => reported.push(operation),
    });
    const started = performance.now();

    expect((await client.analyze("hi")).model).toBe("original");
    expect(performance.now() - started).toBeLessThan(DEFAULT_CACHE_TIMEOUT_MS);
    expect(texts).toEqual(["hi"]);
    expect(reported).toEqual(["get", "set"]);
  });

  it("whose error hook throws still never fails a call", async () => {
    const { fetch } = recording();
    const client = new Detoxify({
      fetch,
      cache: { get: () => Promise.reject(new Error("down")), set: () => undefined },
      onCacheError: () => {
        throw new Error("the hook broke");
      },
    });

    expect((await client.analyze("hi")).model).toBe("original");
  });

  it("refuses a time limit that is not more than 0", () => {
    expect(() => new Detoxify({ cacheTimeoutMs: 0 })).toThrow(RangeError);
  });
});

describe("redisStore", () => {
  it("reads with get and writes with setEx (redis) or setex (ioredis)", async () => {
    for (const method of ["setEx", "setex"] as const) {
      const calls: unknown[][] = [];
      const store = redisStore({
        get: async (key) => (calls.push(["get", key]), "kept"),
        [method]: async (...values: unknown[]) => void calls.push([method, ...values]),
      });

      expect(await store.get("k")).toBe("kept");
      await store.set("k", "v", 60);
      expect(calls).toEqual([
        ["get", "k"],
        [method, "k", 60, "v"],
      ]);
    }
  });

  it("uses its own lifetime when given one", async () => {
    const calls: unknown[][] = [];
    const store = redisStore(
      { get: async () => null, setEx: (...values) => void calls.push(values) },
      { ttlSeconds: 5 },
    );

    await store.set("k", "v", 60);
    expect(calls).toEqual([["k", 5, "v"]]);
  });

  it("refuses something that is not a Redis client, and a bad lifetime", () => {
    expect(() => redisStore({ get: async () => null })).toThrow(TypeError);
    expect(() => redisStore(null as never)).toThrow(TypeError);
    expect(() => redisStore({ get: async () => null, setEx: () => 0 }, { ttlSeconds: 0 })).toThrow(
      RangeError,
    );
  });
});

describe("sqlStore", () => {
  /** The shared statement as this dialect's driver takes it. */
  const expected = (sql: string, dialect: SqlDialect, table = spec.sql.table) => {
    let index = 0;
    const named = sql.replace("{table}", table);

    return dialect === "postgres" ? named.replace(/\?/g, () => `$${++index}`) : named;
  };

  it("sends the shared statements, for every dialect", () => {
    expect(Object.keys(spec.sql.set)).toEqual(spec.sql.dialects);
    for (const dialect of spec.sql.dialects) {
      for (const table of [undefined, "my_cache"]) {
        expect(sqlStatements({ dialect, table })).toEqual({
          createTable: expected(spec.sql.createTable, dialect, table),
          get: expected(spec.sql.get, dialect, table),
          set: expected(spec.sql.set[dialect], dialect, table),
          purge: expected(spec.sql.purge, dialect, table),
        });
      }
    }
  });

  it("refuses a table that is not a plain name, and a dialect it does not know", () => {
    for (const table of ["", "1st", "a-b", "a b", "a;drop table x", 'a"b', "s.t"]) {
      expect(() => sqlStatements({ dialect: "postgres", table }), table).toThrow(TypeError);
    }
    expect(() => sqlStatements({ dialect: "oracle" as never })).toThrow(TypeError);
    expect(() => sqlStore({} as never, { dialect: "postgres" })).toThrow(TypeError);
    expect(() => sqlStore({ query: () => [] }, { dialect: "postgres", ttlSeconds: 1.5 })).toThrow(
      RangeError,
    );
  });

  it("binds key and now to read; key, value and the expiry to write", async () => {
    const calls: unknown[][] = [];
    const store = sqlStore(
      { query: async (sql, values) => (calls.push([sql, values]), { rows: [] }) },
      { dialect: "postgres", now: () => 1000 },
    );

    expect(await store.get("k")).toBeNull();
    await store.set("k", "v", 60);
    await store.purgeExpired();
    await store.createTable();
    expect(calls).toEqual([
      [expected(spec.sql.get, "postgres"), ["k", 1000]],
      [expected(spec.sql.set.postgres, "postgres"), ["k", "v", 1060]],
      [expected(spec.sql.purge, "postgres"), [1000]],
      [expected(spec.sql.createTable, "postgres"), []],
    ]);
  });

  it("reads the row from each driver's shape of answer", async () => {
    const row = { cache_value: "kept" };
    const answers: unknown[] = [{ rows: [row] }, [[row], []], [row]];

    for (const answer of answers) {
      const store = sqlStore({ query: async () => answer }, { dialect: "mysql" });

      expect(await store.get("k"), JSON.stringify(answer)).toBe("kept");
    }
    for (const answer of [{ rows: [] }, [[], []], [], undefined]) {
      const store = sqlStore({ query: async () => answer }, { dialect: "mysql" });

      expect(await store.get("k"), JSON.stringify(answer)).toBeNull();
    }
  });
});

/**
 * Real stores. SQLite needs nothing but a Node that has it. The others run only when their
 * variable names one, with the driver a customer would use.
 */
describe("against real stores", () => {
  /** A clock a week ahead, by which everything kept has expired. */
  const later = () => Math.floor(Date.now() / 1000) + 7 * 24 * 60 * 60;

  /** The whole journey through a client: kept, shared, replaced, expired, purged. */
  async function journey(
    make: (options: { ttlSeconds?: number }) => CacheStore | Promise<CacheStore>,
  ) {
    const text = `journey ${Math.random()}`;
    const { fetch, texts } = recording();
    const errors: unknown[] = [];
    const options = { fetch, onCacheError: (error: unknown) => errors.push(error) };
    const store = await make({});

    const first = await new Detoxify({ ...options, cache: store }).analyze(text);

    expect(await new Detoxify({ ...options, cache: store }).analyze(text)).toEqual(first);
    expect(texts).toEqual([text]);
    // Written again over itself: an upsert, not a second row or an error.
    await store.set(await cacheKey("https://api.detoxify.sh", text), stored, 60);
    expect(await store.get(await cacheKey("https://api.detoxify.sh", text))).toBe(stored);
    expect(await store.get(await cacheKey("https://api.detoxify.sh", `${text} never kept`))) //
      .toBeFalsy();

    // A result kept one second is gone after it.
    const brief = await make({ ttlSeconds: 1 });
    const briefText = `${text} brief`;

    await new Detoxify({ ...options, cache: brief }).analyze(briefText);
    await new Promise((resolve) => setTimeout(resolve, 2100));
    await new Detoxify({ ...options, cache: brief }).analyze(briefText);
    expect(texts).toEqual([text, briefText, briefText]);
    expect(errors).toEqual([]);
  }

  it("SQLite (node:sqlite)", async (context) => {
    const sqlite = await import("node:sqlite").catch(() => null);

    if (!sqlite) return context.skip();
    const db = new sqlite.DatabaseSync(":memory:");
    const first = sqlStore(db, { dialect: "sqlite" });

    await first.createTable();
    await first.createTable();
    await journey((options) => sqlStore(db, { dialect: "sqlite", ...options }));
    const count = () =>
      (db.prepare("SELECT COUNT(*) AS n FROM detoxify_cache").get() as { n: number }).n;

    // Purging leaves what is still good, and takes everything once its time has passed.
    await first.purgeExpired();
    expect(count()).toBeGreaterThan(0);
    await sqlStore(db, { dialect: "sqlite", now: later }).purgeExpired();
    expect(count()).toBe(0);
    db.close();
  });

  it.skipIf(!process.env.DETOXIFY_TEST_POSTGRES_URL)("PostgreSQL (pg)", async () => {
    const { default: pg } = await import("pg");
    const pool = new pg.Pool({ connectionString: process.env.DETOXIFY_TEST_POSTGRES_URL });
    const table = `detoxify_cache_test_${process.pid}`;

    try {
      await sqlStore(pool, { dialect: "postgres", table }).createTable();
      await journey((options) => sqlStore(pool, { dialect: "postgres", table, ...options }));
      const count = async () =>
        (await pool.query(`SELECT COUNT(*)::int AS n FROM ${table}`)).rows[0].n as number;

      await sqlStore(pool, { dialect: "postgres", table }).purgeExpired();
      expect(await count()).toBeGreaterThan(0);
      await sqlStore(pool, { dialect: "postgres", table, now: later }).purgeExpired();
      expect(await count()).toBe(0);
    } finally {
      await pool.query(`DROP TABLE IF EXISTS ${table}`);
      await pool.end();
    }
  });

  it.skipIf(!process.env.DETOXIFY_TEST_MYSQL_URL)("MariaDB or MySQL (mysql2)", async () => {
    const mysql = await import("mysql2/promise");
    const pool = mysql.createPool(process.env.DETOXIFY_TEST_MYSQL_URL!);
    const table = `detoxify_cache_test_${process.pid}`;

    try {
      await sqlStore(pool, { dialect: "mysql", table }).createTable();
      await journey((options) => sqlStore(pool, { dialect: "mysql", table, ...options }));
      const count = async () => {
        const [rows] = await pool.query(`SELECT COUNT(*) AS n FROM ${table}`);

        return Number((rows as { n: number }[])[0]!.n);
      };

      await sqlStore(pool, { dialect: "mysql", table }).purgeExpired();
      expect(await count()).toBeGreaterThan(0);
      await sqlStore(pool, { dialect: "mysql", table, now: later }).purgeExpired();
      expect(await count()).toBe(0);
    } finally {
      await pool.query(`DROP TABLE IF EXISTS ${table}`);
      await pool.end();
    }
  });

  it.skipIf(!process.env.DETOXIFY_TEST_REDIS_URL)("Redis (redis)", async () => {
    const { createClient } = await import("redis");
    const client = createClient({ url: process.env.DETOXIFY_TEST_REDIS_URL });

    await client.connect();
    try {
      await journey((options) => redisStore(client, options));
    } finally {
      await client.quit();
    }
  });

  it.skipIf(!process.env.DETOXIFY_TEST_REDIS_URL)("Redis (ioredis)", async () => {
    const { Redis } = await import("ioredis");
    const client = new Redis(process.env.DETOXIFY_TEST_REDIS_URL!);

    try {
      await journey((options) => redisStore(client, options));
    } finally {
      await client.quit();
    }
  });
});

import type { CacheStore } from "../store.js";

/**
 * What this needs of a Redis client: `get`, and `setEx` (the `redis` package) or `setex`
 * (`ioredis`). Both packages' single clients and cluster clients have them.
 */
export interface RedisLike {
  get(key: string): Promise<string | null | undefined> | string | null | undefined;
  setEx?(key: string, seconds: number, value: string): unknown;
  setex?(key: string, seconds: number, value: string): unknown;
}

export interface RedisStoreOptions {
  /** How long a result is kept, in seconds, in place of the client's six hours. */
  ttlSeconds?: number;
}

/**
 * Keeps results in Redis, or anything that speaks its protocol (Valkey, KeyDB, Dragonfly),
 * through a client you have already connected:
 *
 *     new Detoxify({ cache: redisStore(redis) })
 *
 * This package does not depend on a Redis client; it calls yours.
 */
export function redisStore(client: RedisLike, options: RedisStoreOptions = {}): CacheStore {
  const setEx =
    typeof client?.setEx === "function"
      ? client.setEx.bind(client)
      : typeof client?.setex === "function"
        ? client.setex.bind(client)
        : null;

  if (typeof client?.get !== "function" || !setEx) {
    throw new TypeError("redisStore needs a Redis client with get and setEx (or setex).");
  }
  const fixed = options.ttlSeconds;

  if (fixed !== undefined && (!Number.isInteger(fixed) || fixed < 1)) {
    throw new RangeError("ttlSeconds must be a whole number of seconds, 1 or more.");
  }

  return {
    get: (key) => client.get(key),
    set: (key, value, ttlSeconds) => setEx(key, fixed ?? ttlSeconds, value),
  };
}

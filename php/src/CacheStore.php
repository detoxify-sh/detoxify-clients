<?php

declare(strict_types=1);

namespace DetoxifySh;

/**
 * Somewhere to keep results other than this process's memory: Redis, a database table, anything
 * that can keep a string under a key for a while. Give one as the client's `cache` and every
 * process that shares it shares the results. `Cache\RedisStore`, `Cache\SqlStore` and
 * `Cache\Psr16Store` make one from a connection or cache you already have.
 *
 * A store never fails a call: a `get` that throws is a miss, and a `set` that throws is dropped
 * (see the client's `onCacheError`).
 */
interface CacheStore
{
    /** The string kept under `$key`, or null when there is none. */
    public function get(string $key): ?string;

    /** Keeps `$value` under `$key` for `$ttlSeconds`. */
    public function set(string $key, string $value, int $ttlSeconds): void;
}

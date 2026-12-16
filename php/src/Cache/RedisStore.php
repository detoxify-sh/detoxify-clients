<?php

declare(strict_types=1);

namespace DetoxifySh\Cache;

use DetoxifySh\CacheStore;

/**
 * Keeps results in Redis, or anything that speaks its protocol (Valkey, KeyDB, Dragonfly),
 * through a client you have already connected:
 *
 *     new Client(cache: new RedisStore($redis))
 *
 * It takes the phpredis extension's `Redis` or `RedisCluster`, a `Predis\Client`, or any object
 * with `get($key)` and `setex($key, $seconds, $value)`. This library depends on none of them.
 */
final class RedisStore implements CacheStore
{
    /** @var \Closure(string): mixed */
    private readonly \Closure $get;
    /** @var \Closure(string, int, string): mixed */
    private readonly \Closure $setex;

    /**
     * @param object $client Your connected Redis client.
     * @param int|null $ttlSeconds How long a result is kept, in place of the client's six hours.
     */
    public function __construct(object $client, private readonly ?int $ttlSeconds = null)
    {
        // Asked this way, not with method_exists: Predis answers every command through __call.
        $get = [$client, 'get'];
        $setex = [$client, 'setex'];
        if (!is_callable($get) || !is_callable($setex)) {
            throw new \InvalidArgumentException('RedisStore needs a Redis client with get and setex.');
        }
        if ($ttlSeconds !== null && $ttlSeconds < 1) {
            throw new \InvalidArgumentException('ttlSeconds must be 1 or more.');
        }
        $this->get = $get(...);
        $this->setex = $setex(...);
    }

    public function get(string $key): ?string
    {
        // phpredis answers false for no value, Predis null.
        $value = ($this->get)($key);

        return is_string($value) ? $value : null;
    }

    public function set(string $key, string $value, int $ttlSeconds): void
    {
        // phpredis can answer false where it does not throw.
        if (($this->setex)($key, $this->ttlSeconds ?? $ttlSeconds, $value) === false) {
            throw new \RuntimeException('Redis did not keep the value.');
        }
    }
}

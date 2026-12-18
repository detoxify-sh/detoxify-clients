<?php

declare(strict_types=1);

namespace DetoxifySh\Cache;

use DetoxifySh\CacheStore;

/**
 * Keeps results in the cache your framework already has: any PSR-16 cache
 * (`Psr\SimpleCache\CacheInterface`), such as Symfony's `Psr16Cache` or Laravel's
 * `Cache::store()`.
 *
 *     new Client(cache: new Psr16Store($cache))
 *
 * PSR-16 does not allow `:` in a key, so here the key's colons are dots:
 * `detoxify.v1.<hash>` (`detoxify.v3.<hash>` for a call that names a model), 76 characters.
 * Clients in other languages that reach the same server directly use `detoxify:v1:<hash>` and
 * so do not share these entries.
 *
 * This library does not depend on `psr/simple-cache`: it takes any object with PSR-16's `get`
 * and `set`.
 */
final class Psr16Store implements CacheStore
{
    /** @var \Closure(string, mixed): mixed */
    private readonly \Closure $get;
    /** @var \Closure(string, mixed, int): mixed */
    private readonly \Closure $set;

    /**
     * @param object $cache A PSR-16 cache.
     * @param int|null $ttlSeconds How long a result is kept, in place of the client's six hours.
     */
    public function __construct(object $cache, private readonly ?int $ttlSeconds = null)
    {
        $get = [$cache, 'get'];
        $set = [$cache, 'set'];
        if (!is_callable($get) || !is_callable($set)) {
            throw new \InvalidArgumentException('Psr16Store needs a PSR-16 cache, with get and set.');
        }
        if ($ttlSeconds !== null && $ttlSeconds < 1) {
            throw new \InvalidArgumentException('ttlSeconds must be 1 or more.');
        }
        $this->get = $get(...);
        $this->set = $set(...);
    }

    public function get(string $key): ?string
    {
        $value = ($this->get)(strtr($key, ':', '.'), null);

        return is_string($value) ? $value : null;
    }

    public function set(string $key, string $value, int $ttlSeconds): void
    {
        if (($this->set)(strtr($key, ':', '.'), $value, $this->ttlSeconds ?? $ttlSeconds) === false) {
            throw new \RuntimeException('The cache did not keep the value.');
        }
    }
}

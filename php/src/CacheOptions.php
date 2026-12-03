<?php

declare(strict_types=1);

namespace DetoxifySh;

/**
 * How a client keeps the results of recent calls.
 *
 * Up to `$maxSize` results are kept, the least recently used going first; 0 keeps none. Each is
 * kept `$maxAge` seconds after it was fetched, however often it is read; null keeps it until it
 * is pushed out.
 */
final class CacheOptions
{
    public const DEFAULT_MAX_SIZE = 1000;

    /** Six hours, in seconds. */
    public const DEFAULT_MAX_AGE = 21600.0;

    /** @var \Closure(): float */
    public readonly \Closure $clock;

    /**
     * @param (callable(): float)|null $clock A monotonic clock in seconds. For tests; the default
     *     is `hrtime()`.
     */
    public function __construct(
        public readonly int $maxSize = self::DEFAULT_MAX_SIZE,
        public readonly ?float $maxAge = self::DEFAULT_MAX_AGE,
        ?callable $clock = null,
    ) {
        if ($maxSize < 0) {
            throw new \InvalidArgumentException('The cache\'s maxSize must be 0 or more.');
        }
        if ($maxAge !== null && !($maxAge > 0)) {
            throw new \InvalidArgumentException('The cache\'s maxAge must be more than 0, or null.');
        }
        $this->clock = $clock !== null
            ? \Closure::fromCallable($clock)
            : static fn (): float => hrtime(true) / 1e9;
    }
}

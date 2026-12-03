<?php

declare(strict_types=1);

namespace DetoxifySh;

/**
 * A least-recently-used cache with an optional time to live, kept in an array, whose order is
 * insertion order: re-inserting a key on every read makes the first key the least recently used.
 *
 * Reading an entry makes it recently used but does not extend its life: its age is measured from
 * when it was stored, so a result read constantly is still refetched after `maxAge` (and a change
 * of model on the server is picked up).
 *
 * @internal
 */
final class LruCache
{
    /**
     * Keyed by the caller's string; PHP turns a numeric string key into an int, which reads back
     * the same.
     *
     * @var array<array-key, array{AnalyzeResult, float}>
     */
    private array $entries = [];

    public function __construct(public readonly CacheOptions $options = new CacheOptions())
    {
    }

    public function count(): int
    {
        return count($this->entries);
    }

    public function get(string $key): ?AnalyzeResult
    {
        if (!array_key_exists($key, $this->entries)) {
            return null;
        }
        $entry = $this->entries[$key];
        unset($this->entries[$key]);
        if ($this->options->maxAge !== null && ($this->options->clock)() - $entry[1] >= $this->options->maxAge) {
            return null;
        }
        $this->entries[$key] = $entry;

        return $entry[0];
    }

    public function set(string $key, AnalyzeResult $value): void
    {
        if ($this->options->maxSize === 0) {
            return;
        }
        unset($this->entries[$key]);
        if (count($this->entries) >= $this->options->maxSize) {
            unset($this->entries[array_key_first($this->entries)]);
        }
        $this->entries[$key] = [$value, ($this->options->clock)()];
    }

    public function clear(): void
    {
        $this->entries = [];
    }
}

/** How `Detoxify` keeps the results of recent calls. */
export interface CacheOptions {
  /** How many results to keep; the least recently used goes first. Default 1000; 0 keeps none. */
  maxSize?: number;
  /**
   * How long a result is kept after it was fetched, in milliseconds, however often it is read.
   * Default six hours; `null` keeps it until it is evicted.
   */
  maxAgeMs?: number | null;
  /** A monotonic clock in milliseconds. For tests; the default is `performance.now`. */
  now?: () => number;
}

export const DEFAULT_CACHE_MAX_SIZE = 1000;
export const DEFAULT_CACHE_MAX_AGE_MS = 6 * 60 * 60 * 1000;

/**
 * A least-recently-used cache with an optional time to live, kept in a `Map`, whose iteration
 * order is insertion order: re-inserting a key on every read makes the first key the least
 * recently used.
 *
 * Reading an entry makes it recently used but does not extend its life: the age is measured
 * from when it was stored, so a result read constantly is still refetched after `maxAgeMs`
 * (and a change of model on the server is picked up).
 */
export class LRUCache<K, V> {
  readonly maxSize: number;
  readonly maxAgeMs: number | null;
  readonly #now: () => number;
  readonly #entries = new Map<K, { value: V; storedAt: number }>();

  constructor(options: CacheOptions = {}) {
    const maxSize = options.maxSize ?? DEFAULT_CACHE_MAX_SIZE;
    const maxAgeMs = options.maxAgeMs === undefined ? DEFAULT_CACHE_MAX_AGE_MS : options.maxAgeMs;

    if (!Number.isInteger(maxSize) || maxSize < 0) {
      throw new RangeError("cache.maxSize must be a whole number, 0 or more.");
    }
    if (maxAgeMs !== null && !(maxAgeMs > 0)) {
      throw new RangeError("cache.maxAgeMs must be more than 0, or null.");
    }
    this.maxSize = maxSize;
    this.maxAgeMs = maxAgeMs;
    this.#now = options.now ?? (() => performance.now());
  }

  get size(): number {
    return this.#entries.size;
  }

  get(key: K): V | undefined {
    const entry = this.#entries.get(key);

    if (!entry) return undefined;
    this.#entries.delete(key);
    if (this.maxAgeMs !== null && this.#now() - entry.storedAt >= this.maxAgeMs) return undefined;
    this.#entries.set(key, entry);

    return entry.value;
  }

  set(key: K, value: V): void {
    if (this.maxSize === 0) return;
    this.#entries.delete(key);
    if (this.#entries.size >= this.maxSize) {
      const oldest = this.#entries.keys().next();

      if (!oldest.done) this.#entries.delete(oldest.value);
    }
    this.#entries.set(key, { value, storedAt: this.#now() });
  }

  clear(): void {
    this.#entries.clear();
  }
}

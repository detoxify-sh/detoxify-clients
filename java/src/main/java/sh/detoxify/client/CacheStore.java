package sh.detoxify.client;

/**
 * Somewhere to keep results other than this process's memory: Redis, a database table, anything
 * that can keep a string under a key for a while. Give one to {@link
 * Detoxify.Builder#cacheStore(CacheStore)} and every process that shares it shares the results.
 * {@link RedisCacheStore} and {@link SqlCacheStore} make one from a connection you already have.
 *
 * <p>Both methods may block and may throw anything. A store never fails a call: a {@code get}
 * that throws or is slow is a miss, and a {@code set} that throws or is slow is dropped (see
 * {@link Detoxify.Builder#cacheTimeout(java.time.Duration)} and {@link
 * Detoxify.Builder#onCacheError(java.util.function.BiConsumer)}). They are called from several
 * threads at once.
 */
public interface CacheStore {
  /** The string kept under {@code key}, or null when there is none. */
  String get(String key) throws Exception;

  /** Keeps {@code value} under {@code key} for {@code ttlSeconds}. */
  void set(String key, String value, long ttlSeconds) throws Exception;
}

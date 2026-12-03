package sh.detoxify.client;

import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.function.LongSupplier;

/**
 * A least-recently-used cache with an optional time to live, kept in a {@link LinkedHashMap} in
 * insertion order: re-inserting a key on every read makes the first key the least recently used.
 *
 * <p>Reading an entry makes it recently used but does not extend its life: its age is measured
 * from when it was stored, so a result read constantly is still refetched after {@code maxAge} (and
 * a change of model on the server is picked up). Safe to share between threads.
 */
final class LruCache<K, V> {
  private static final class Entry<V> {
    final V value;
    final long storedAt;

    Entry(V value, long storedAt) {
      this.value = value;
      this.storedAt = storedAt;
    }
  }

  private final int maxSize;
  /** In nanoseconds, or -1 for no limit. */
  private final long maxAgeNanos;

  private final LongSupplier nanoTime;
  private final LinkedHashMap<K, Entry<V>> entries = new LinkedHashMap<>();

  LruCache(CacheOptions options) {
    this.maxSize = options.getMaxSize();
    this.maxAgeNanos = options.getMaxAge() == null ? -1 : options.getMaxAge().toNanos();
    this.nanoTime = options.getClock();
  }

  synchronized int size() {
    return entries.size();
  }

  /** The value stored under {@code key}, or null. */
  synchronized V get(K key) {
    Entry<V> entry = entries.remove(key);
    if (entry == null) return null;
    // A difference, not a comparison of two readings: nanoTime may wrap.
    if (maxAgeNanos >= 0 && nanoTime.getAsLong() - entry.storedAt >= maxAgeNanos) return null;
    entries.put(key, entry);
    return entry.value;
  }

  synchronized void put(K key, V value) {
    if (maxSize == 0) return;
    entries.remove(key);
    if (entries.size() >= maxSize) {
      Iterator<K> oldest = entries.keySet().iterator();
      oldest.next();
      oldest.remove();
    }
    entries.put(key, new Entry<>(value, nanoTime.getAsLong()));
  }

  synchronized void clear() {
    entries.clear();
  }
}

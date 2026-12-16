import 'store.dart';

export 'store.dart' show CacheOptions, defaultCacheMaxAge, defaultCacheMaxSize;

/// A least-recently-used cache with an optional time to live, kept in a `LinkedHashMap` (Dart's
/// default `Map`), whose iteration order is insertion order: re-inserting a key on every read
/// makes the first key the least recently used.
///
/// Reading an entry makes it recently used but does not extend its life: the age is measured
/// from when it was stored, so a result read constantly is still refetched after `maxAge` (and a
/// change of model on the server is picked up).
///
/// Not synchronised: an isolate runs one piece of Dart at a time, and nothing here awaits.
class LruCache<K, V> {
  LruCache([CacheOptions options = const CacheOptions()])
      : maxSize = options.maxSize,
        maxAge = options.maxAge,
        _now = options.now ?? _stopwatch() {
    if (maxSize < 0) {
      throw ArgumentError.value(maxSize, 'cache.maxSize', 'must be 0 or more');
    }
    final maxAge = this.maxAge;
    if (maxAge != null && maxAge <= Duration.zero) {
      throw ArgumentError.value(
          maxAge, 'cache.maxAge', 'must be more than zero, or null');
    }
  }

  final int maxSize;
  final Duration? maxAge;
  final Duration Function() _now;

  // Monotonic, unlike DateTime.now(), so a change to the wall clock neither expires every
  // entry at once nor keeps one forever.
  static Duration Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  final _entries = <K, ({V value, Duration storedAt})>{};

  int get length => _entries.length;

  V? get(K key) {
    final entry = _entries.remove(key);
    if (entry == null) return null;
    final maxAge = this.maxAge;
    if (maxAge != null && _now() - entry.storedAt >= maxAge) return null;
    _entries[key] = entry;
    return entry.value;
  }

  void set(K key, V value) {
    if (maxSize == 0) return;
    _entries.remove(key);
    if (_entries.length >= maxSize) _entries.remove(_entries.keys.first);
    _entries[key] = (value: value, storedAt: _now());
  }

  void clear() => _entries.clear();
}

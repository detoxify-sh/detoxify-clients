import 'package:detoxify_sh/src/lru.dart';
import 'package:test/test.dart';

/// A clock that moves only when told to.
({Duration Function() now, void Function(Duration) advance}) _clock() {
  var now = Duration.zero;
  return (now: () => now, advance: (by) => now += by);
}

void main() {
  group('LruCache', () {
    test('returns what was stored, and nothing for a key it does not hold', () {
      final cache = LruCache<String, int>()..set('a', 1);
      expect(cache.get('a'), 1);
      expect(cache.get('b'), isNull);
    });

    test('defaults to 1000 entries kept six hours', () {
      final cache = LruCache<String, int>();
      expect(cache.maxSize, 1000);
      expect(cache.maxAge, const Duration(hours: 6));
      expect(const CacheOptions().maxSize, defaultCacheMaxSize);
      expect(const CacheOptions().maxAge, defaultCacheMaxAge);
    });

    test('evicts the least recently used entry, where reading an entry uses it',
        () {
      final cache = LruCache<String, int>(const CacheOptions(maxSize: 2))
        ..set('a', 1)
        ..set('b', 2)
        ..get('a')
        ..set('c', 3);
      expect(cache.get('b'), isNull);
      expect(cache.get('a'), 1);
      expect(cache.get('c'), 3);
      expect(cache.length, 2);
    });

    test(
        'expires an entry maxAge after it was stored, however often it is read',
        () {
      final time = _clock();
      final cache = LruCache<String, int>(CacheOptions(
          maxAge: const Duration(milliseconds: 100), now: time.now))
        ..set('a', 1);
      time.advance(const Duration(milliseconds: 60));
      expect(cache.get('a'), 1);
      time.advance(const Duration(milliseconds: 39));
      expect(cache.get('a'), 1);
      time.advance(const Duration(milliseconds: 1));
      expect(cache.get('a'), isNull);
      expect(cache.length, 0);
    });

    test('keeps entries indefinitely with maxAge null', () {
      final time = _clock();
      final cache =
          LruCache<String, int>(CacheOptions(maxAge: null, now: time.now))
            ..set('a', 1);
      time.advance(const Duration(days: 365));
      expect(cache.get('a'), 1);
    });

    test('replaces an entry stored again, and restarts its age', () {
      final time = _clock();
      final cache = LruCache<String, int>(CacheOptions(
          maxSize: 2, maxAge: const Duration(milliseconds: 100), now: time.now))
        ..set('a', 1)
        ..set('b', 2);
      time.advance(const Duration(milliseconds: 90));
      cache.set('a', 10);
      expect(cache.length, 2);
      time.advance(const Duration(milliseconds: 90));
      expect(cache.get('a'), 10);
      expect(cache.get('b'), isNull);
    });

    test('keeps nothing with maxSize 0', () {
      final cache = LruCache<String, int>(const CacheOptions(maxSize: 0))
        ..set('a', 1);
      expect(cache.get('a'), isNull);
    });

    test('clears', () {
      final cache = LruCache<String, int>()
        ..set('a', 1)
        ..clear();
      expect(cache.get('a'), isNull);
    });

    test('refuses a size or an age that makes no sense', () {
      expect(() => LruCache<String, int>(const CacheOptions(maxSize: -1)),
          throwsArgumentError);
      expect(
          () =>
              LruCache<String, int>(const CacheOptions(maxAge: Duration.zero)),
          throwsArgumentError);
      expect(
          () => LruCache<String, int>(
              const CacheOptions(maxAge: Duration(seconds: -5))),
          throwsArgumentError);
    });
  });
}

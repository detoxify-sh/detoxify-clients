import 'dart:async';
import 'dart:convert';

import 'result.dart';
import 'sha256.dart';

/// What `Detoxify`'s `cache` takes: [CacheOptions], to keep results in memory, or a
/// [CacheStore], to keep them somewhere else.
sealed class DetoxifyCache {}

/// How `Detoxify` keeps the results of recent calls in memory.
///
/// The default keeps 1,000 results, each for six hours from when it was fetched. Pass
/// `cache: null` to `Detoxify` (or `maxSize: 0`) to turn it off.
final class CacheOptions implements DetoxifyCache {
  const CacheOptions({
    this.maxSize = defaultCacheMaxSize,
    this.maxAge = defaultCacheMaxAge,
    this.now,
  });

  /// How many results to keep; the least recently used goes first. 0 keeps none.
  final int maxSize;

  /// How long a result is kept after it was fetched, however often it is read. Null keeps it
  /// until it is evicted.
  final Duration? maxAge;

  /// A monotonic clock. For tests; the default is a `Stopwatch` started with the cache.
  final Duration Function()? now;
}

const defaultCacheMaxSize = 1000;
const defaultCacheMaxAge = Duration(hours: 6);

/// Somewhere to keep results other than this isolate's memory: Redis, a database table, a
/// file, anything that can keep a string under a key for a while. Give one as `Detoxify`'s
/// `cache` and everything that shares it shares the results.
///
/// Either method may answer at once or with a `Future`. A store never fails a call: a [get]
/// that throws or is slow is a miss, and a [set] that throws or is slow is dropped (see
/// `Detoxify`'s `cacheTimeout` and `onCacheError`).
abstract interface class CacheStore implements DetoxifyCache {
  /// The string kept under [key], or null when there is none.
  FutureOr<String?> get(String key);

  /// Keeps [value] under [key] for [ttlSeconds].
  FutureOr<void> set(String key, String value, int ttlSeconds);
}

/// Which operation of a [CacheStore] failed.
enum CacheOperation { get, set }

/// Told of each failure of a [CacheStore]: what it threw, or a `TimeoutException` when it
/// was too slow.
typedef CacheErrorHandler = void Function(
  Object error,
  CacheOperation operation,
);

/// What every key starts with. The format's version is in it, so a later format never reads
/// as this one.
const cacheKeyPrefix = 'detoxify:v1:';

/// What the key of a request that names a model starts with.
const modelCacheKeyPrefix = 'detoxify:v3:';

/// How long a result is kept in a store, counted from when it was fetched.
const cacheTtlSeconds = 6 * 60 * 60;

const defaultCacheTimeout = Duration(milliseconds: 250);

/// The key a result is kept under: a hash of the address and the text, never the text itself,
/// so a store holds nothing a person wrote. The same in every Detoxify client, so clients in
/// different languages share one store.
///
/// With no [model] named the key is what it was before there were models to name, so results
/// kept then are still found. A named model has a prefix and a hash of its own.
String cacheKey(String baseUrl, String text, {String? model}) {
  final address = baseUrl.replaceFirst(RegExp(r'/+$'), '');
  final digest = sha256(utf8
      .encode(model == null ? '$address\n$text' : '$address\n$model\n$text'));
  final hex =
      StringBuffer(model == null ? cacheKeyPrefix : modelCacheKeyPrefix);
  for (final byte in digest) {
    hex.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return hex.toString();
}

/// A result as a store keeps it: the API's own JSON, with the scores the result has, and
/// nothing else.
String encodeResult(AnalyzeResult result) => jsonEncode(result.toJson());

/// What a store answered, as a result; null for anything that is not one.
AnalyzeResult? decodeResult(String? value) {
  if (value == null) return null;
  try {
    return readResult(jsonDecode(value));
  } on FormatException {
    return null;
  }
}

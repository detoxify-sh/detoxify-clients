/// The client for the Detoxify API: toxicity scores for any text, from one call.
///
/// ```dart
/// import 'package:detoxify_sh/detoxify_sh.dart';
///
/// final detoxify = Detoxify(); // reads DETOXIFY_API_KEY
/// final result = await detoxify.analyze('You are a wonderful person');
/// ```
library;

export 'src/client.dart' show Detoxify, defaultBaseUrl;
export 'src/errors.dart' hide exceptionFor;
export 'src/lru.dart'
    show CacheOptions, defaultCacheMaxAge, defaultCacheMaxSize;
export 'src/result.dart' show AnalyzeResult, Scores;
export 'src/segments.dart' show maxTextLength;
export 'src/version.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'errors.dart';
import 'lru.dart';
import 'result.dart';
import 'segments.dart';
import 'version.dart';

/// The production API.
const defaultBaseUrl = 'https://api.detoxify.sh';

/// Codes that may succeed if the same call is made again.
const _retriedCodes = {
  'rate_limited',
  'overloaded',
  'auth_unavailable',
  'metering_unavailable',
  'analysis_failed',
  'analysis_timeout',
};

/// The longest wait a `Retry-After` can ask for; a longer one is waited this long.
const _maxRetryAfter = Duration(seconds: 60);

/// The Detoxify API.
///
/// ```dart
/// final detoxify = Detoxify(); // reads DETOXIFY_API_KEY
/// final result = await detoxify.analyze('You are a wonderful person');
/// print(result.scores.toxicity);
/// ```
///
/// Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
/// network failures) are retried, waiting as the API asks or backing off. A call the API served
/// but whose answer was lost on the way back is charged again when retried.
///
/// Results are cached in memory (see [CacheOptions]); errors never are. Keep one client and
/// reuse it, and [close] it when done.
///
/// It uses `dart:io`, so it runs on the server and the command line, not in a browser (where
/// the API key would be anyone's anyway).
class Detoxify {
  /// Makes a client.
  ///
  /// - [apiKey]: your API key (`dtx_...`). When omitted (or null), the `DETOXIFY_API_KEY`
  ///   environment variable is used. Dart cannot tell an omitted argument from a null one, so
  ///   to call without a key even when the variable is set, pass `useEnvironmentKey: false`.
  ///   With no key, calls are anonymous and get the small anonymous allowance.
  /// - [baseUrl]: defaults to https://api.detoxify.sh.
  /// - [timeout]: how long one attempt may take.
  /// - [maxRetries]: how many times to retry a call that may succeed if retried.
  /// - [cache]: keeps recent results in memory, so analyzing the same text again neither calls
  ///   the API nor is charged. Null turns it off.
  /// - [splitLongTexts]: sends a text longer than the API takes in one request
  ///   ([maxTextLength]) as several, cut between sentences where it can be. Each segment is a
  ///   request of its own, and is charged as one. With false a long text is sent whole and the
  ///   API refuses it ([InvalidRequestException]).
  /// - [httpClient]: an `HttpClient` to use (for a proxy, say). The client closes it in
  ///   [close] only if it made it.
  /// - [sleep] and [environment]: for tests. The defaults wait for real and read
  ///   `Platform.environment`.
  Detoxify({
    String? apiKey,
    bool useEnvironmentKey = true,
    String baseUrl = defaultBaseUrl,
    this.timeout = const Duration(seconds: 30),
    this.maxRetries = 2,
    CacheOptions? cache = const CacheOptions(),
    this.splitLongTexts = true,
    HttpClient? httpClient,
    Future<void> Function(Duration delay)? sleep,
    Map<String, String>? environment,
  })  : baseUrl = baseUrl.replaceFirst(RegExp(r'/+$'), ''),
        _apiKey = _keyFrom(apiKey, useEnvironmentKey, environment),
        _http = httpClient ?? HttpClient(),
        _ownsHttp = httpClient == null,
        _sleep = sleep ?? Future<void>.delayed,
        _cache = cache == null ? null : LruCache(cache) {
    if (maxRetries < 0) {
      throw ArgumentError.value(maxRetries, 'maxRetries', 'must be 0 or more');
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be more than zero');
    }
    // Parsed now so a malformed address fails here, not on the first call.
    _endpoint = Uri.parse('${this.baseUrl}/v1/analyze');
    // A connection that never opens has no request to abort when the attempt's deadline
    // passes, so it is given the same deadline.
    if (_ownsHttp) _http.connectionTimeout = timeout;
  }

  final String baseUrl;
  final Duration timeout;
  final int maxRetries;
  final bool splitLongTexts;
  final String? _apiKey;
  final HttpClient _http;
  final bool _ownsHttp;
  final Future<void> Function(Duration) _sleep;
  final LruCache<String, AnalyzeResult>? _cache;
  final _random = Random();
  late final Uri _endpoint;

  static String? _keyFrom(
      String? given, bool useEnvironment, Map<String, String>? environment) {
    // An empty key is no key, wherever it came from: an unset variable in a deployment is often
    // set to the empty string rather than left out.
    if (given != null && given.isNotEmpty) return given;
    if (given != null || !useEnvironment) return null;
    final fromEnvironment =
        (environment ?? Platform.environment)['DETOXIFY_API_KEY'];
    return fromEnvironment == null || fromEnvironment.isEmpty
        ? null
        : fromEnvironment;
  }

  /// Scores one piece of text. Throws a [DetoxifyException] (or one of its subclasses).
  ///
  /// A text too long for one request is sent in segments (see [splitLongTexts]), and each
  /// score is the highest among them: a text is as toxic as its worst part. Use
  /// [analyzeSegments] for each segment's own scores.
  ///
  /// The text is not otherwise checked here: the API decides what is empty, so this client
  /// cannot disagree with a server whose rules change.
  Future<AnalyzeResult> analyze(String text) async {
    final results = await analyzeSegments(text);
    final first = results.first;
    // The cache's own instance, which is immutable and so safe to hand out.
    if (results.length == 1) return first;
    double highest(double Function(Scores) score) =>
        results.map((result) => score(result.scores)).reduce(max);

    return AnalyzeResult(
      model: first.model,
      scores: Scores(
        toxicity: highest((scores) => scores.toxicity),
        severeToxicity: highest((scores) => scores.severeToxicity),
        obscene: highest((scores) => scores.obscene),
        threat: highest((scores) => scores.threat),
        insult: highest((scores) => scores.insult),
        identityAttack: highest((scores) => scores.identityAttack),
      ),
    );
  }

  /// Scores a text segment by segment: one result for each segment it was sent in, in order.
  /// Always a list, of one result when the text fits in one request (or [splitLongTexts] is
  /// off). Segments are sent one after another; the first error is thrown and nothing more is
  /// sent.
  Future<List<AnalyzeResult>> analyzeSegments(String text) async {
    final results = <AnalyzeResult>[];

    for (final segment in splitLongTexts ? segmentsOf(text) : [text]) {
      results.add(await _analyzeOne(segment));
    }
    return results;
  }

  /// One request's worth of text: from the cache, or from the API with retries.
  Future<AnalyzeResult> _analyzeOne(String text) async {
    final cached = _cache?.get(text);
    if (cached != null) return cached;
    final body = utf8.encode(jsonEncode({'text': text}));

    for (var retry = 0;; retry++) {
      final outcome = await _attempt(body);
      switch (outcome) {
        case _Success(:final result):
          _cache?.set(text, result);
          return result;
        case _Failure(:final error, :final retryable):
          if (!retryable || retry >= maxRetries) throw error;
          final retryAfter = error.retryAfter;
          await _sleep(retryAfter == null
              ? _backoff(retry)
              : (retryAfter > _maxRetryAfter ? _maxRetryAfter : retryAfter));
      }
    }
  }

  /// Half a second, doubling with each retry, with jitter of half either way so that clients
  /// failing together do not retry together.
  Duration _backoff(int retry) => Duration(
      microseconds:
          (500000 * pow(2, retry) * (0.5 + _random.nextDouble())).round());

  /// Closes the connections this client keeps open. With [force], calls in flight fail.
  void close({bool force = false}) {
    if (_ownsHttp) _http.close(force: force);
  }

  Future<_Outcome> _attempt(List<int> body) async {
    HttpClientRequest? request;
    int status;
    Duration? retryAfter;
    String text;

    try {
      // One deadline over the whole attempt, connecting and reading included, as in the other
      // clients; HttpClient's own timeouts cover only parts of it.
      (status, retryAfter, text) = await () async {
        final sent = request = await _http.postUrl(_endpoint);
        final headers = sent.headers;
        headers.set(HttpHeaders.acceptHeader, 'application/json');
        headers.contentType = ContentType.json;
        headers.set(HttpHeaders.userAgentHeader, userAgent);
        final key = _apiKey;
        if (key != null) {
          headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
        }
        headers.contentLength = body.length;
        sent.add(body);
        final response = await sent.close();
        final bytes =
            await response.fold(<int>[], (all, chunk) => all..addAll(chunk));
        return (
          response.statusCode,
          _parseRetryAfter(
              response.headers.value(HttpHeaders.retryAfterHeader)),
          utf8.decode(bytes, allowMalformed: true),
        );
      }()
          .timeout(timeout);
    } on TimeoutException catch (cause) {
      // Abandoning the future is not enough: abort, so the connection is not left reading.
      request?.abort(cause);
      return _Failure(
        NetworkException(
            'The API did not answer within ${timeout.inMilliseconds} ms.',
            cause: cause),
        retryable: true,
      );
    } on IOException catch (cause) {
      // SocketException, HttpException, TlsException and the like.
      return _Failure(
          NetworkException('The API could not be reached.', cause: cause),
          retryable: true);
    }

    final json = _parseJson(text);
    if (status == 200) {
      final result = readResult(json);
      return result == null
          ? _Failure(_unexpected(status, retryAfter), retryable: false)
          : _Success(result);
    }

    final error = _readError(json);
    if (error == null) {
      // A proxy's page in front of the API: worth another try when it says the API is away.
      return _Failure(_unexpected(status, retryAfter),
          retryable: status >= 502 && status <= 504);
    }
    return _Failure(
      exceptionFor(error.message,
          code: error.code,
          status: status,
          details: error.details,
          helpUrl: error.helpUrl,
          retryAfter: retryAfter),
      retryable: _retriedCodes.contains(error.code),
    );
  }

  /// `detoxify-sh-dart/<version> (dart/<SDK version>)`. `Platform.version` continues with the
  /// channel, build date and platform, which say nothing the API needs.
  static final String userAgent =
      'detoxify-sh-dart/$packageVersion (dart/${Platform.version.split(' ').first})';
}

sealed class _Outcome {}

final class _Success extends _Outcome {
  _Success(this.result);
  final AnalyzeResult result;
}

final class _Failure extends _Outcome {
  _Failure(this.error, {required this.retryable});
  final DetoxifyException error;
  final bool retryable;
}

DetoxifyException _unexpected(int status, Duration? retryAfter) =>
    DetoxifyException(
        'The API answered with an unexpected response (HTTP $status).',
        code: 'unexpected_response',
        status: status,
        retryAfter: retryAfter);

Object? _parseJson(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}

({String code, String message, List<ErrorDetail>? details, String? helpUrl})?
    _readError(Object? json) {
  if (json is! Map<String, Object?>) return null;
  final error = json['error'];
  if (error is! Map<String, Object?>) return null;
  final code = error['code'];
  final message = error['message'];
  if (code is! String || message is! String) return null;
  final details = error['details'];
  final helpUrl = error['help_url'];

  return (
    code: code,
    message: message,
    details: details is List<Object?>
        ? [
            for (final detail in details)
              if (detail is Map<String, Object?>)
                ErrorDetail(
                    path: '${detail['path']}', message: '${detail['message']}'),
          ]
        : null,
    helpUrl: helpUrl is String ? helpUrl : null,
  );
}

/// `Retry-After` as a duration, from either form it may take (seconds, or an HTTP date).
Duration? _parseRetryAfter(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (RegExp(r'^\d+$').hasMatch(trimmed)) {
    // Too many digits for an int is still "a very long time": the cap applies.
    return Duration(seconds: int.tryParse(trimmed) ?? _maxRetryAfter.inSeconds);
  }
  try {
    final wait = HttpDate.parse(trimmed).difference(DateTime.now());
    // Whole seconds, rounded up, as the header itself counts.
    return wait.isNegative
        ? Duration.zero
        : Duration(seconds: (wait.inMilliseconds / 1000).ceil());
  } on Exception {
    return null;
  }
}

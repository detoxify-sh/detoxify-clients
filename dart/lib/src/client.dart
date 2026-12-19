import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'device.dart';
import 'errors.dart';
import 'lru.dart';
import 'result.dart';
import 'segments.dart';
import 'store.dart';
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

/// How long [Detoxify.waitForResult] waits for a result unless told otherwise.
const defaultWaitTimeout = Duration(seconds: 60);

/// The waits between `waitForResult`'s asks: half a second, doubling, never over five.
const _firstWait = Duration(milliseconds: 500);
const _longestWait = Duration(seconds: 5);

const _apiKeyPrefix = 'dtx_';
const _publishableKeyPrefix = 'dtxp_';

/// Whether this program was compiled with Flutter. `dart:ui` exists only there (on every
/// Flutter target, in debug and release builds, and under `flutter test`) and never on the
/// plain Dart VM or in a `dart compile exe` program, and the compiler states which libraries
/// exist as `dart.library.*` constants. Read as a constant, rather than through a conditional
/// import of a second file, because it is the same fact (a conditional import tests the very
/// same constant), it needs no stub library, and the compiler folds it. The web
/// (`dart.library.js_interop`) is not asked about: this package's transport is `dart:io`,
/// which does not work there at all.
const _flutter = bool.fromEnvironment('dart.library.ui');

/// Where the client runs.
enum DetoxifyMode {
  /// On your server, with your API key.
  server,

  /// In an app on someone's device, where an API key must never be, with a publishable key
  /// your server minted.
  client;

  /// The mode of a [Detoxify] made without one: [client] in a Flutter app, which can only be
  /// on someone's device, and [server] everywhere else (the Dart VM and compiled
  /// command-line programs). Decided when the program is compiled.
  static const DetoxifyMode platformDefault = _flutter ? client : server;
}

/// The mode of a client given [mode] (null when left out) and whether it was given a
/// publishable key, a provider of them or a device key, which only client mode has a use
/// for. An explicit mode always wins, so those with `DetoxifyMode.server` are still refused.
///
/// Not exported. It takes [platformDefault] so that the tests, which run on the Dart VM, can
/// make a client as one is made in a Flutter app.
DetoxifyMode resolveMode(
  DetoxifyMode? mode, {
  required bool clientCredential,
  DetoxifyMode platformDefault = DetoxifyMode.platformDefault,
}) =>
    mode ?? (clientCredential ? DetoxifyMode.client : platformDefault);

/// How a client in client mode gets a publishable key: usually a request to a route on your
/// own server that calls [Detoxify.createPublishableKey]. Called before the first request
/// that needs a key, and again when the API says the key has expired.
typedef PublishableKeyProvider = FutureOr<String> Function();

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
/// Results are cached in memory (see [CacheOptions]) or in a store you give (see
/// [CacheStore]); errors never are. Keep one client and
/// reuse it, and [close] it when done.
///
/// In an app (Flutter, say), never use your API key: anyone with the app could read it. Your
/// server mints a short-lived publishable key ([createPublishableKey]), and the app uses that:
///
/// ```dart
/// final detoxify = Detoxify(publishableKeyProvider: fetchKeyFromYourServer);
/// ```
///
/// That client is in client mode, as is every client made in a Flutter app
/// ([DetoxifyMode.platformDefault]).
///
/// It uses `dart:io`, so it runs on servers, the command line, phones and desktops, not on the
/// web platform.
class Detoxify {
  /// Makes a client.
  ///
  /// - [mode]: [DetoxifyMode.server] or [DetoxifyMode.client]. In client mode the client
  ///   refuses an API key instead of using one where it could leak, and never reads the
  ///   environment. Left out, it is client mode when a [publishableKey], a
  ///   [publishableKeyProvider] or a [deviceKey] is given, and otherwise
  ///   [DetoxifyMode.platformDefault]: client in a Flutter app, server anywhere else. A mode
  ///   given here always wins.
  /// - [apiKey]: server mode. Your API key (`dtx_...`). When omitted (or null), the
  ///   `DETOXIFY_API_KEY` environment variable is used. Dart cannot tell an omitted argument
  ///   from a null one, so to call without a key even when the variable is set, pass
  ///   `useEnvironmentKey: false`. With no key, calls are anonymous and get the small
  ///   anonymous allowance.
  /// - [publishableKey]: client mode. A publishable key (`dtxp_...`) from your server.
  /// - [publishableKeyProvider]: client mode. A function that fetches a publishable key from
  ///   your server; with it the client replaces an expired key by itself. Given both, the
  ///   [publishableKey] is used until it expires. With neither, calls are anonymous.
  /// - [deviceKey]: client mode. The device key the publishable key is locked to; each
  ///   request is then signed with it.
  /// - [model]: the model to score with, for every call that does not name one itself:
  ///   `textdetox`, say, which reads many languages, returns only `toxicity`, needs a paid
  ///   plan and costs more units. Left out, none is named, which is the API's default model
  ///   (`original`).
  /// - [baseUrl]: defaults to https://api.detoxify.sh.
  /// - [timeout]: how long one attempt may take.
  /// - [maxRetries]: how many times to retry a call that may succeed if retried.
  /// - [cache]: keeps recent results in memory, so analyzing the same text again neither calls
  ///   the API nor is charged. Null turns it off. Or a [CacheStore], to keep results somewhere
  ///   else, such as Redis, a database or the device's storage, in place of memory. A store
  ///   that fails or is slow never fails a call.
  /// - [cacheTimeout]: how long one read or write of a [CacheStore] may take. Past it a read
  ///   is a miss and a write is dropped.
  /// - [onCacheError]: told when a [CacheStore] fails or is too slow. Nothing is logged
  ///   otherwise.
  /// - [splitLongTexts]: sends a text longer than the model takes in one request
  ///   ([maxTextLengths]) as several, cut between sentences where it can be. Each segment is a
  ///   request of its own, and is charged as one. With false a long text is sent whole and the
  ///   API refuses it ([InvalidRequestException]).
  /// - [httpClient]: an `HttpClient` to use (for a proxy, say). The client closes it in
  ///   [close] only if it made it.
  /// - [sleep] and [environment]: for tests. The defaults wait for real and read
  ///   `Platform.environment`.
  ///
  /// Throws a [DetoxifyException] with code `invalid_configuration` for a key in the wrong
  /// place: an API key in client mode, or a publishable key, a provider or a device key in
  /// server mode. And for a [model] that is empty.
  Detoxify({
    DetoxifyMode? mode,
    String? apiKey,
    bool useEnvironmentKey = true,
    String? publishableKey,
    PublishableKeyProvider? publishableKeyProvider,
    DeviceKey? deviceKey,
    String? model,
    String baseUrl = defaultBaseUrl,
    Duration timeout = const Duration(seconds: 30),
    int maxRetries = 2,
    DetoxifyCache? cache = const CacheOptions(),
    Duration cacheTimeout = defaultCacheTimeout,
    CacheErrorHandler? onCacheError,
    bool splitLongTexts = true,
    HttpClient? httpClient,
    Future<void> Function(Duration delay)? sleep,
    Map<String, String>? environment,
  }) : this._(
          resolveMode(mode,
              clientCredential: publishableKey != null ||
                  publishableKeyProvider != null ||
                  deviceKey != null),
          apiKey,
          useEnvironmentKey,
          publishableKey,
          publishableKeyProvider,
          deviceKey,
          model,
          baseUrl,
          timeout,
          maxRetries,
          cache,
          cacheTimeout,
          onCacheError,
          splitLongTexts,
          httpClient,
          sleep,
          environment,
        );

  /// The mode is settled before anything else, because every key is checked against it.
  Detoxify._(
    this.mode,
    String? apiKey,
    bool useEnvironmentKey,
    String? publishableKey,
    PublishableKeyProvider? publishableKeyProvider,
    DeviceKey? deviceKey,
    String? model,
    String baseUrl,
    this.timeout,
    this.maxRetries,
    DetoxifyCache? cache,
    this.cacheTimeout,
    this._onCacheError,
    this.splitLongTexts,
    HttpClient? httpClient,
    Future<void> Function(Duration delay)? sleep,
    Map<String, String>? environment,
  )   : baseUrl = baseUrl.replaceFirst(RegExp(r'/+$'), ''),
        // The keys are checked before anything is made, so a refusal leaves nothing to close.
        _apiKey = _apiKeyFor(mode, apiKey, useEnvironmentKey, environment),
        _publishableKey = _publishableKeyFor(
            mode, publishableKey, publishableKeyProvider, deviceKey),
        _provider = publishableKeyProvider,
        _deviceKey = deviceKey,
        model = _checkedModel(model),
        _http = httpClient ?? HttpClient(),
        _ownsHttp = httpClient == null,
        _sleep = sleep ?? Future<void>.delayed,
        _cache = cache is CacheOptions ? LruCache(cache) : null,
        _store = cache is CacheStore ? cache : null {
    if (cacheTimeout <= Duration.zero) {
      throw ArgumentError.value(
          cacheTimeout, 'cacheTimeout', 'must be more than zero');
    }
    if (maxRetries < 0) {
      throw ArgumentError.value(maxRetries, 'maxRetries', 'must be 0 or more');
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be more than zero');
    }
    // Parsed now so a malformed address fails here, not on the first call.
    _analyzeUrl = Uri.parse('${this.baseUrl}/v1/analyze');
    _publishableKeysUrl = Uri.parse('${this.baseUrl}/v1/publishable-keys');
    // A connection that never opens has no request to abort when the attempt's deadline
    // passes, so it is given the same deadline.
    if (_ownsHttp) _http.connectionTimeout = timeout;
  }

  /// The mode in force: the one given, or the one chosen for it (see the constructor).
  final DetoxifyMode mode;

  /// The model calls are scored with unless they name one; null for the API's default.
  final String? model;
  final String baseUrl;
  final Duration timeout;
  final int maxRetries;

  /// How long one read or write of a [CacheStore] may take.
  final Duration cacheTimeout;
  final bool splitLongTexts;
  final String? _apiKey;

  /// Client mode: the key in use, how to get another, and the fetch under way if there is one.
  String? _publishableKey;
  final PublishableKeyProvider? _provider;
  Future<String>? _fetchingKey;
  final DeviceKey? _deviceKey;
  final HttpClient _http;
  final bool _ownsHttp;
  final Future<void> Function(Duration) _sleep;
  final LruCache<String, AnalyzeResult>? _cache;
  final CacheStore? _store;
  final CacheErrorHandler? _onCacheError;
  final _random = Random();
  late final Uri _analyzeUrl;
  late final Uri _publishableKeysUrl;

  static String? _apiKeyFor(DetoxifyMode mode, String? given,
      bool useEnvironment, Map<String, String>? environment) {
    if (mode == DetoxifyMode.client) {
      // The environment is not read at all: on a device it is not the app's to trust, and
      // nothing there should be able to hand this client a key.
      if (given != null && given.isNotEmpty) {
        throw configurationException(
            'An API key must not be used in client mode: anyone with the app could read it. '
            'Mint a publishable key on your server (createPublishableKey) and pass it as '
            'publishableKey. (Client mode is the default in a Flutter app and with a '
            'publishable key, a provider or a device key; code that does run on your server '
            'sets mode: DetoxifyMode.server.)');
      }
      return null;
    }
    final key = _keyFrom(given, useEnvironment, environment);
    if (key != null && key.startsWith(_publishableKeyPrefix)) {
      throw configurationException(
          'A publishable key is for client mode: pass it as publishableKey, not as the '
          'API key.');
    }
    return key;
  }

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

  static String? _publishableKeyFor(DetoxifyMode mode, String? given,
      PublishableKeyProvider? provider, DeviceKey? deviceKey) {
    if (mode == DetoxifyMode.client) {
      return given == null ? null : _checkedPublishableKey(given);
    }
    if (given != null || provider != null || deviceKey != null) {
      throw configurationException(
          'publishableKey, publishableKeyProvider and deviceKey are for client mode: leave '
          'mode out, or set mode: DetoxifyMode.client.');
    }
    return null;
  }

  /// A model's name as given, or null for none. An empty one is a mistake in the setup.
  static String? _checkedModel(String? model) {
    if (model != null && model.isEmpty) {
      throw configurationException(
          "model must be the name of a model, such as 'textdetox'.");
    }
    return model;
  }

  /// The memory cache's key: one model's result for a text is never another's, and no model
  /// named is the default model, as it is to the API. The model's length comes first so that
  /// no text can be mistaken for a model and a text.
  static String _memoryKey(String text, String? model) {
    final name = model ?? defaultModel;
    return '${name.length}:$name$text';
  }

  /// A publishable key as given or fetched, or the reason it cannot be one. The key is never
  /// part of the message.
  static String _checkedPublishableKey(String key) {
    if (key.isEmpty) {
      throw configurationException(
          'The publishable key must not be empty (dtxp_...).');
    }
    if (key.startsWith(_apiKeyPrefix)) {
      throw configurationException(
          'That is an API key, not a publishable key. An API key must never reach an app: '
          'have your server mint a publishable key (createPublishableKey) and send that.');
    }
    return key;
  }

  /// Server mode. Mints a publishable key for an app to call the API with, so your API key
  /// never leaves your server. Send its [PublishableKey.key] to the app. Its calls count
  /// against your account exactly as your own do. Minting is free.
  ///
  /// - [expiresIn]: how long the key works, from a minute to a day, in whole seconds. The
  ///   API's default is an hour.
  /// - [allowedOrigins]: origins the key may be used from, such as `https://app.example.com`
  ///   or `https://*.example.com`. Browsers enforce this; a program can send any origin, so
  ///   also keep the key short-lived or capped.
  /// - [deviceKey]: locks the key to one device: the [DeviceKey.thumbprint] the app sent.
  /// - [maxUnits]: the most units the key may use in its life.
  /// - [label]: your own name for whoever the key is for, shown beside its usage. No personal
  ///   data.
  ///
  /// Retried like [analyze], and never cached.
  Future<PublishableKey> createPublishableKey({
    Duration? expiresIn,
    List<String>? allowedOrigins,
    String? deviceKey,
    int? maxUnits,
    String? label,
  }) async {
    if (mode != DetoxifyMode.server) {
      throw configurationException(
          'A client in client mode cannot mint publishable keys: do it on your server.');
    }
    if (_apiKey == null) {
      throw configurationException(
          'Minting a publishable key needs your API key.');
    }

    return _call(
      _ApiRequest.post(_publishableKeysUrl, {
        if (expiresIn != null) 'expires_in': expiresIn.inSeconds,
        if (allowedOrigins != null) 'allowed_origins': allowedOrigins,
        if (deviceKey != null) 'device_key': deviceKey,
        if (maxUnits != null) 'max_units': maxUnits,
        if (label != null) 'label': label,
      }),
      readPublishableKey,
    );
  }

  /// Server mode. Hands a text over to be scored later, and returns at once with the id its
  /// result will have. When it is scored, the webhooks of [environment] are each sent the
  /// result (check a delivery with `verifyWebhook`); [getResult] and [waitForResult] fetch it
  /// by the id. Needs a paid plan. Costs what [analyze] costs, once it is scored.
  ///
  /// [environment] is one of your account's environments (`production`, say). [model] is as
  /// for [analyze].
  ///
  /// The text is sent whole: one longer than the model takes is refused by the API
  /// ([InvalidRequestException]). Use [submitLarge] for those. Nothing is read from or kept
  /// in the cache.
  Future<Submission> submit(
    String text, {
    required String environment,
    String? model,
  }) async {
    final inForce = _submitting(environment, model);
    return _submitOne(text, environment, inForce);
  }

  /// [submit] for a text of any length: a text longer than the model takes is sent in
  /// segments, cut as [analyze] cuts it (whatever [splitLongTexts] says), and each segment is
  /// a submission of its own, with its own id and its own delivery. One submission per
  /// segment, in order; always a list.
  ///
  /// Segments are sent one after another. The first error is thrown and nothing more is sent,
  /// but the segments already taken stay taken: they are scored, charged and delivered.
  Future<List<Submission>> submitLarge(
    String text, {
    required String environment,
    String? model,
  }) async {
    final inForce = _submitting(environment, model);
    final submissions = <Submission>[];

    for (final segment in segmentsOf(text, maxTextLengthOf(inForce))) {
      submissions.add(await _submitOne(segment, environment, inForce));
    }
    return submissions;
  }

  /// Server mode. The result of an asynchronous call, by the id [submit] answered with: a
  /// [PendingResult], a [CompletedResult] with the scores, or a [FailedResult] with why. A
  /// failed result is returned, not thrown. An id that is not yours, or is no longer kept
  /// (three days after your last call for it), throws a [DetoxifyException] of code
  /// `not_found`. Free.
  ///
  /// Retried like [analyze], and never cached.
  Future<AsyncResult> getResult(String id) async {
    _serverOnly('fetch a result');
    if (id.isEmpty) {
      throw ArgumentError.value(id, 'id', "must be the result's id");
    }
    return _call(
      _ApiRequest.get(Uri.parse('$baseUrl/v1/results/${_pathSegment(id)}')),
      readAsyncResult,
    );
  }

  /// Server mode. Asks for a result until it is no longer pending, and returns it: a
  /// [CompletedResult] or a [FailedResult]. It asks at once, then after half a second, then
  /// after twice as long each time up to five seconds. If the waits would add up to more than
  /// [timeout], it throws a [DetoxifyException] of code `wait_timeout`: the result may still
  /// come, so ask again later or rely on your webhook.
  Future<AsyncResult> waitForResult(
    String id, {
    Duration timeout = defaultWaitTimeout,
  }) async {
    var waited = Duration.zero;

    for (var wait = _firstWait;; wait = wait * 2) {
      if (wait > _longestWait) wait = _longestWait;
      final result = await getResult(id);
      if (result is! PendingResult) return result;
      if (waited + wait > timeout) throw waitTimeoutException(waited);
      await _sleep(wait);
      waited += wait;
    }
  }

  /// What [submit] and [submitLarge] check before sending anything; answers the model in
  /// force.
  String? _submitting(String environment, String? model) {
    _serverOnly('make an asynchronous call');
    if (environment.isEmpty) {
      throw ArgumentError.value(
        environment,
        'environment',
        "must be the environment whose webhooks get the result, such as 'production'",
      );
    }
    return _checkedModel(model) ?? this.model;
  }

  Future<Submission> _submitOne(
    String text,
    String environment,
    String? model,
  ) =>
      _call(
        _ApiRequest.post(
          _analyzeUrl,
          {
            'text': text,
            if (model != null) 'model': model,
            'environment': environment,
          },
          // Taken, to be answered later. Scores at once (a 200) are not what was asked for.
          ok: 202,
        ),
        readSubmission,
      );

  /// Asynchronous calls and their results are a server's: the API refuses a publishable key
  /// for them, so a client in client mode says so before sending anything.
  void _serverOnly(String what) {
    if (mode != DetoxifyMode.server) {
      throw configurationException(
        'A client in client mode cannot $what: do it on your server, with your API key.',
      );
    }
  }

  /// Scores one piece of text. Throws a [DetoxifyException] (or one of its subclasses).
  ///
  /// A text too long for one request is sent in segments (see [splitLongTexts]), and each
  /// score is the highest among them: a text is as toxic as its worst part. Use
  /// [analyzeSegments] for each segment's own scores.
  ///
  /// [model] is the model to score this text with, in place of the client's.
  ///
  /// The text is not otherwise checked here: the API decides what is empty, so this client
  /// cannot disagree with a server whose rules change.
  Future<AnalyzeResult> analyze(String text, {String? model}) async {
    final results = await analyzeSegments(text, model: model);
    final first = results.first;
    // The cache's own instance, which is immutable and so safe to hand out.
    if (results.length == 1) return first;
    // Only the scores the model has: one the first segment lacks stays absent.
    double? highest(double? Function(Scores) score) => score(first.scores) ==
            null
        ? null
        : results.map((result) => score(result.scores)).nonNulls.reduce(max);

    return AnalyzeResult(
      model: first.model,
      scores: Scores(
        toxicity: highest((scores) => scores.toxicity)!,
        severeToxicity: highest((scores) => scores.severeToxicity),
        obscene: highest((scores) => scores.obscene),
        threat: highest((scores) => scores.threat),
        insult: highest((scores) => scores.insult),
        identityAttack: highest((scores) => scores.identityAttack),
        sexualExplicit: highest((scores) => scores.sexualExplicit),
      ),
    );
  }

  /// Scores a text segment by segment: one result for each segment it was sent in, in order.
  /// Always a list, of one result when the text fits in one request (or [splitLongTexts] is
  /// off). Segments are sent one after another; the first error is thrown and nothing more is
  /// sent. [model] is as for [analyze].
  Future<List<AnalyzeResult>> analyzeSegments(String text,
      {String? model}) async {
    final inForce = _checkedModel(model) ?? this.model;
    final limit = maxTextLengthOf(inForce);
    final results = <AnalyzeResult>[];

    for (final segment in splitLongTexts ? segmentsOf(text, limit) : [text]) {
      results.add(await _analyzeOne(segment, inForce));
    }
    return results;
  }

  /// One request's worth of text: from the cache, or from the API with retries.
  Future<AnalyzeResult> _analyzeOne(String text, String? model) async {
    final store = _store;
    final key = store == null
        ? _memoryKey(text, model)
        : cacheKey(baseUrl, text, model: model);
    final cached = store == null
        ? _cache?.get(key)
        : decodeResult(await _storeCall<String?>(
            CacheOperation.get, () => store.get(key)));
    if (cached != null) return cached;
    final result = await _call(
        // No model named is no `model` sent: the request it always was.
        _ApiRequest.post(
            _analyzeUrl, {'text': text, if (model != null) 'model': model}),
        readResult);
    if (store == null) {
      _cache?.set(key, result);
    } else {
      // Waited for, up to the limit, so the result is kept by the time the caller has it.
      await _storeCall<void>(CacheOperation.set,
          () => store.set(key, encodeResult(result), cacheTtlSeconds));
    }
    return result;
  }

  /// One read or write of the store, which may throw, fail later or never answer. None of
  /// those may fail the call it is part of: each is reported and answers nothing.
  Future<T?> _storeCall<T>(
      CacheOperation operation, FutureOr<T> Function() call) async {
    try {
      // Future.sync, so that a store that throws before it returns a future is caught too.
      // A store still working when the limit passes is left to finish; its answer, or its
      // error, is then ignored.
      return await Future.sync(call).timeout(cacheTimeout);
    } catch (error) {
      try {
        _onCacheError?.call(error, operation);
      } catch (_) {
        // A hook that throws must not fail the call either.
      }
      return null;
    }
  }

  /// One call to the API: its attempts, the waits between them, and one change of key.
  Future<T> _call<T extends Object>(
      _ApiRequest request, T? Function(Object? json) read) async {
    var refreshed = false;

    for (var retry = 0;;) {
      final credential = await _credential();
      final outcome = await _attempt(request, read, credential);
      switch (outcome) {
        case _Success(:final result):
          return result;
        case _Failure(:final error, :final retryable):
          // An expired publishable key is not a failure to wait out: get another and send the
          // request again at once. Once for each call, so a server handing out dead keys ends
          // in its error, not in a loop.
          if (error.code == 'publishable_key_expired' &&
              _provider != null &&
              credential != null &&
              !refreshed) {
            refreshed = true;
            await _replaceKey(credential);
            continue;
          }
          if (!retryable || retry >= maxRetries) throw error;
          final retryAfter = error.retryAfter;
          await _sleep(retryAfter == null
              ? _backoff(retry)
              : (retryAfter > _maxRetryAfter ? _maxRetryAfter : retryAfter));
          retry++;
      }
    }
  }

  /// The key to send: the API key, or the publishable key, fetched if there is none yet.
  Future<String?> _credential() async {
    if (mode == DetoxifyMode.server) return _apiKey;
    final key = _publishableKey;
    return key != null || _provider == null ? key : _fetchKey();
  }

  /// Fetches a key to replace [stale], unless a call in flight beside this one already has.
  Future<void> _replaceKey(String stale) async {
    if (_publishableKey == stale) _publishableKey = null;
    if (_publishableKey == null) await _fetchKey();
  }

  /// Asks the provider for a key. Calls in flight together share one fetch.
  Future<String> _fetchKey() => _fetchingKey ??= _fetchNewKey();

  Future<String> _fetchNewKey() async {
    // Started a tick later, so that the fetch is in place as the one under way before a
    // provider that throws at once can clear it. Otherwise its failure would be kept.
    await null;
    try {
      return _publishableKey = _checkedPublishableKey(await _provider!());
    } finally {
      // A failed fetch is not kept either: the next call asks again.
      _fetchingKey = null;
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

  Future<_Outcome<T>> _attempt<T extends Object>(_ApiRequest api,
      T? Function(Object? json) read, String? credential) async {
    final url = api.url;
    final body = api.body;
    final device = _deviceKey;
    // Signed before the deadline starts: it is ours to do, not the API's to answer. A new
    // proof for every attempt, because the API takes each only once.
    final proof = credential == null || device == null
        ? null
        : await deviceProof(device,
            method: api.method, url: url, publishableKey: credential);
    HttpClientRequest? request;
    int status;
    Duration? retryAfter;
    String text;

    try {
      // One deadline over the whole attempt, connecting and reading included, as in the other
      // clients; HttpClient's own timeouts cover only parts of it.
      (status, retryAfter, text) = await () async {
        final sent = request = await _http.openUrl(api.method, url);
        final headers = sent.headers;
        headers.set(HttpHeaders.acceptHeader, 'application/json');
        if (body != null) headers.contentType = ContentType.json;
        headers.set(HttpHeaders.userAgentHeader, userAgent);
        if (credential != null) {
          headers.set(HttpHeaders.authorizationHeader, 'Bearer $credential');
        }
        if (proof != null) headers.set('DPoP', proof);
        if (body != null) {
          headers.contentLength = body.length;
          sent.add(body);
        }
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
    // The one status that is this call's answer. Any other 2xx is not: scores in answer to
    // `submit`, or a 202 in answer to `analyze`, falls through to "unexpected" below.
    if (status == api.ok) {
      final result = read(json);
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

/// One request to the API: what is sent, and the status that is its answer.
final class _ApiRequest {
  _ApiRequest.post(this.url, Map<String, Object?> json, {this.ok = 200})
      : method = 'POST',
        body = utf8.encode(jsonEncode(json));

  /// Nothing in a body, and so no content type either.
  _ApiRequest.get(this.url)
      : method = 'GET',
        body = null,
        ok = 200;

  final String method;
  final Uri url;
  final List<int>? body;
  final int ok;
}

const _unreserved =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';

/// An id as one segment of a path, whatever it holds: every byte but letters, digits and
/// `-._~` percent-encoded, so no id can name another path. By hand, because
/// `Uri.encodeComponent` leaves `!*'()` as they are.
String _pathSegment(String id) {
  final out = StringBuffer();
  for (final byte in utf8.encode(id)) {
    final character = String.fromCharCode(byte);
    if (byte < 0x80 && _unreserved.contains(character)) {
      out.write(character);
    } else {
      out
        ..write('%')
        ..write(byte.toRadixString(16).toUpperCase().padLeft(2, '0'));
    }
  }
  return out.toString();
}

sealed class _Outcome<T> {}

final class _Success<T> extends _Outcome<T> {
  _Success(this.result);
  final T result;
}

final class _Failure<T> extends _Outcome<T> {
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

// The pluggable cache: what conformance/cache.json says every client's store must do.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:detoxify_sh/src/result.dart' show readResult;
import 'package:detoxify_sh/src/store.dart';
import 'package:test/test.dart';

final _spec = jsonDecode(
    File.fromUri(Directory.current.uri.resolve('../conformance/cache.json'))
        .readAsStringSync(encoding: utf8)) as Map<String, Object?>;

List<Map<String, Object?>> _list(String name) =>
    (_spec[name]! as List<Object?>).cast<Map<String, Object?>>();

const _scores = {
  'toxicity': 0.9,
  'severe_toxicity': 0.1,
  'obscene': 0.8,
  'threat': 0.01,
  'insult': 0.7,
  'identity_attack': 0.02,
};
const _body = {'model': 'detoxify', 'scores': _scores};
const _oneScore = {
  'model': 'textdetox',
  'scores': {'toxicity': 0.9}
};

/// A real server that answers every text with the same scores (the one score of `textdetox`
/// when that is the model named), or with an error while [failing], and records the texts and
/// bodies it was sent.
class _Api {
  _Api._(this._server);

  static Future<_Api> start() async {
    final api = _Api._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    api._server.listen(api._serve);
    addTearDown(() => api._server.close(force: true));
    return api;
  }

  final HttpServer _server;
  final texts = <String>[];
  final bodies = <Map<String, Object?>>[];
  var failing = false;

  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> _serve(HttpRequest request) async {
    final body = jsonDecode(await utf8.decoder.bind(request).join())
        as Map<String, Object?>;
    texts.add(body['text'] as String? ?? '');
    bodies.add(body);
    request.response.statusCode = failing ? 400 : 200;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(failing
        ? {
            'error': {'code': 'invalid_request', 'message': 'No.'}
          }
        : body['model'] == 'textdetox'
            ? _oneScore
            : _body));
    await request.response.close();
  }
}

/// A store in a map, which records what it was asked.
class _MapStore implements CacheStore {
  final entries = <String, String>{};
  final gets = <String>[];
  final sets = <({String key, String value, int ttlSeconds})>[];

  @override
  Future<String?> get(String key) async {
    gets.add(key);
    return entries[key];
  }

  @override
  Future<void> set(String key, String value, int ttlSeconds) async {
    sets.add((key: key, value: value, ttlSeconds: ttlSeconds));
    entries[key] = value;
  }
}

/// A store made of two functions, for the ones that misbehave.
class _Store implements CacheStore {
  _Store({this.onGet, this.onSet});

  final FutureOr<String?> Function(String key)? onGet;
  final FutureOr<void> Function(String key, String value)? onSet;

  @override
  FutureOr<String?> get(String key) => onGet?.call(key);

  @override
  FutureOr<void> set(String key, String value, int ttlSeconds) =>
      onSet?.call(key, value);
}

Detoxify _client(
  _Api api,
  CacheStore store, {
  Duration cacheTimeout = defaultCacheTimeout,
  CacheErrorHandler? onCacheError,
  String? baseUrl,
  String? publishableKey,
}) {
  final client = Detoxify(
    baseUrl: baseUrl ?? api.url,
    environment: const {},
    cache: store,
    cacheTimeout: cacheTimeout,
    onCacheError: onCacheError,
    publishableKey: publishableKey,
    maxRetries: 0,
  );
  addTearDown(() => client.close(force: true));
  return client;
}

void main() {
  group('the shared format', () {
    test("has this client's constants", () {
      expect(cacheKeyPrefix, _spec['keyPrefix']);
      expect(cacheTtlSeconds, _spec['ttlSeconds']);
      expect(defaultCacheTimeout.inMilliseconds, _spec['timeoutMs']);
    });

    test('derives every example key', () {
      final keys = _list('keys');
      expect(keys, isNotEmpty);
      for (final example in keys) {
        final baseUrl = example['baseUrl']! as String;
        // Absent for a request that names no model.
        final model = example['model'] as String?;
        final text = example['text']! as String;
        expect(cacheKey(baseUrl, text, model: model), example['key'],
            reason: text);
        // The address is the same with any slashes at its end.
        expect(cacheKey('$baseUrl//', text, model: model), example['key'],
            reason: text);
      }
    });

    test('has one key for no model and for the default model named', () {
      const base = 'https://api.example.test';
      expect(
          cacheKey(base, 'hello'), cacheKey(base, 'hello', model: 'detoxify'));
      expect(cacheKey(base, 'hello'),
          isNot(cacheKey(base, 'hello', model: 'textdetox')));
    });

    test("reads the default model's answer with one score, as any other's", () {
      expect(
          decodeResult('{"model":"detoxify","scores":{"toxicity":0.4}}'),
          const AnalyzeResult(
              model: 'detoxify', scores: Scores(toxicity: 0.4)));
    });

    test('reads every example value, and its own writing of it', () {
      final values = _list('values');
      expect(values, isNotEmpty);
      for (final example in values) {
        final value = example['value']! as String;
        final expected = readResult(example['result'])!;
        final read = decodeResult(value);
        expect(read, expected, reason: value);
        expect(decodeResult(encodeResult(read!)), expected, reason: value);
      }
    });

    test('writes the model and the six scores, compactly, and nothing else',
        () {
      final written = encodeResult(readResult(_body)!);
      expect(written, isNot(contains(' ')));
      expect(written, isNot(contains('\n')));
      expect(jsonDecode(written), _body);
    });

    test("writes only the scores a result has, in the API's order", () {
      expect(encodeResult(readResult(_oneScore)!),
          '{"model":"textdetox","scores":{"toxicity":0.9}}');
      expect(
          encodeResult(readResult({
            'model': 'a-later-model',
            'scores': {'insult': 0.7, 'something_new': 1, 'toxicity': 0.9},
          })!),
          '{"model":"a-later-model","scores":{"toxicity":0.9,"insult":0.7}}');
    });

    test('reads every invalid value as nothing', () {
      final invalid = (_spec['invalidValues']! as List<Object?>).cast<String>();
      expect(invalid, isNotEmpty);
      for (final value in invalid) {
        expect(decodeResult(value), isNull, reason: value);
      }
      expect(decodeResult(null), isNull);
    });
  });

  group('a cache store', () {
    test('is used in place of memory, under the shared key, for six hours',
        () async {
      final api = await _Api.start();
      final store = _MapStore();
      final client = _client(api, store);
      final first = await client.analyze('hello');
      final key = cacheKey(api.url, 'hello');
      expect(store.gets, [key]);
      expect(store.sets, hasLength(1));
      expect(store.sets.single.key, key);
      expect(store.sets.single.ttlSeconds, 21600);
      expect(jsonDecode(store.sets.single.value), _body);

      expect(await client.analyze('hello'), first);
      expect(api.texts, ['hello']);
      expect(store.sets, hasLength(1));
      // Not in memory as well: with the entry gone, the API is asked again.
      store.entries.clear();
      await client.analyze('hello');
      expect(api.texts, ['hello', 'hello']);
    });

    test('shares a result between clients', () async {
      final api = await _Api.start();
      final store = _MapStore();
      final first = await _client(api, store).analyze('hello');
      final second = await _client(api, store).analyze('hello');
      expect(second, first);
      expect(api.texts, ['hello']);
    });

    test('never holds the text', () async {
      final api = await _Api.start();
      final store = _MapStore();
      const text = 'a secret sentence nobody else should read';
      await _client(api, store).analyze(text);
      final held = jsonEncode(store.entries);
      expect(held, isNot(contains(text)));
      expect(held, isNot(contains('secret')));
      expect(store.entries.keys.single,
          matches(RegExp(r'^detoxify:v4:[0-9a-f]{64}$')));
    });

    test("keeps each address's results apart, whatever slashes end it",
        () async {
      final api = await _Api.start();
      final store = _MapStore();
      final other = api.url.replaceFirst('127.0.0.1', 'localhost');
      await _client(api, store).analyze('hello');
      await _client(api, store, baseUrl: '${api.url}/').analyze('hello');
      expect(api.texts, ['hello']);
      await _client(api, store, baseUrl: other).analyze('hello');
      expect(api.texts, ['hello', 'hello']);
      expect(store.entries, hasLength(2));
    });

    test(
        "keeps each model's results under keys of their own, and no model's with the default's",
        () async {
      final api = await _Api.start();
      final store = _MapStore();
      final client = _client(api, store);
      final base = client.baseUrl;

      expect((await client.analyze('hello')).model, 'detoxify');
      expect((await client.analyze('hello', model: 'textdetox')).toJson(),
          _oneScore);
      // Each again: answered by the store, one entry each. The default model named is the
      // entry of no model.
      await client.analyze('hello');
      expect(
          await client.analyze('hello', model: 'detoxify'), readResult(_body));
      expect((await client.analyze('hello', model: 'textdetox')).scores,
          const Scores(toxicity: 0.9));

      expect(api.bodies, [
        {'text': 'hello'},
        {'text': 'hello', 'model': 'textdetox'},
      ]);
      expect(store.entries, {
        cacheKey(base, 'hello'): jsonEncode(_body),
        cacheKey(base, 'hello', model: 'textdetox'):
            '{"model":"textdetox","scores":{"toxicity":0.9}}',
      });
      expect(
          cacheKey(base, 'hello', model: 'detoxify'), cacheKey(base, 'hello'));
    });

    test('keeps each segment of a long text under its own key', () async {
      final api = await _Api.start();
      final store = _MapStore();
      final client = _client(api, store);
      final text = '${'a' * (maxTextLength - 1)}. ${'b' * 10}';
      final results = await client.analyzeSegments(text);
      expect(results, hasLength(2));
      expect(store.entries.keys.toSet(),
          {for (final segment in api.texts) cacheKey(api.url, segment)});
      await client.analyze(text);
      expect(api.texts, hasLength(2));
    });

    test('does not keep an error', () async {
      final api = await _Api.start();
      final store = _MapStore();
      final client = _client(api, store);
      api.failing = true;
      await expectLater(
          client.analyze('hello'), throwsA(isA<InvalidRequestException>()));
      expect(store.sets, isEmpty);
      api.failing = false;
      await client.analyze('hello');
      await client.analyze('hello');
      expect(api.texts, ['hello', 'hello']);
    });

    test('treats a value that is not a result as a miss, and replaces it',
        () async {
      final api = await _Api.start();
      final store = _MapStore();
      final errors = <Object>[];
      final client =
          _client(api, store, onCacheError: (error, _) => errors.add(error));
      final key = cacheKey(api.url, 'hello');
      for (final value
          in (_spec['invalidValues']! as List<Object?>).cast<String>()) {
        api.texts.clear();
        store.entries[key] = value;
        await client.analyze('hello');
        expect(api.texts, ['hello'], reason: value);
        expect(decodeResult(store.entries[key]), isNotNull, reason: value);
      }
      expect(errors, isEmpty);
    });

    test('may answer at once, without a future', () async {
      final api = await _Api.start();
      final entries = <String, String>{};
      final client = _client(
          api,
          _Store(
              onGet: (key) => entries[key],
              onSet: (key, value) {
                entries[key] = value;
              }));
      await client.analyze('hello');
      await client.analyze('hello');
      expect(api.texts, ['hello']);
    });

    test('that throws or fails never fails a call, and is reported', () async {
      final failures = <String, CacheStore>{
        'throws': _Store(
            onGet: (_) => throw StateError('get'),
            onSet: (_, __) => throw StateError('set')),
        'fails later': _Store(
            onGet: (_) => Future.error(StateError('get')),
            onSet: (_, __) => Future.error(StateError('set'))),
      };
      for (final MapEntry(key: name, value: store) in failures.entries) {
        final api = await _Api.start();
        final reported = <(String, CacheOperation)>[];
        final client = _client(api, store,
            onCacheError: (error, operation) =>
                reported.add(((error as StateError).message, operation)));
        final result = await client.analyze('hello');
        expect(result.scores.toxicity, 0.9, reason: name);
        expect(reported,
            [('get', CacheOperation.get), ('set', CacheOperation.set)],
            reason: name);
        expect(CacheOperation.get.name, 'get');
        expect(CacheOperation.set.name, 'set');
      }
    });

    test('that fails is silent without a hook', () async {
      final api = await _Api.start();
      final client = _client(
          api,
          _Store(
              onGet: (_) => throw StateError('get'),
              onSet: (_, __) => Future.error(StateError('set'))));
      expect((await client.analyze('hello')).model, 'detoxify');
    });

    test('that never answers is given up on after the time limit', () async {
      final api = await _Api.start();
      final never = Completer<String?>();
      final reported = <(Object, CacheOperation)>[];
      final client = _client(
        api,
        _Store(onGet: (_) => never.future, onSet: (_, __) => never.future),
        cacheTimeout: const Duration(milliseconds: 30),
        onCacheError: (error, operation) => reported.add((error, operation)),
      );
      final watch = Stopwatch()..start();
      final result = await client.analyze('hello');
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(watch.elapsed,
          greaterThanOrEqualTo(const Duration(milliseconds: 50)));
      expect(result.scores.toxicity, 0.9);
      expect(reported.map((report) => report.$2),
          [CacheOperation.get, CacheOperation.set]);
      expect(reported.map((report) => report.$1),
          everyElement(isA<TimeoutException>()));
    });

    test('that fails after the time limit is not heard of again', () async {
      final api = await _Api.start();
      final late = Completer<String?>();
      final reported = <CacheOperation>[];
      final client = _client(
        api,
        _Store(onGet: (_) => late.future),
        cacheTimeout: const Duration(milliseconds: 20),
        onCacheError: (_, operation) => reported.add(operation),
      );
      await client.analyze('hello');
      // Were this error unhandled, the test's zone would fail the test.
      late.completeError(StateError('too late'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(reported, [CacheOperation.get]);
    });

    test('whose error hook throws still never fails a call', () async {
      final api = await _Api.start();
      var called = 0;
      final client = _client(
        api,
        _Store(
            onGet: (_) => throw StateError('get'),
            onSet: (_, __) => throw StateError('set')),
        onCacheError: (_, __) {
          called++;
          throw StateError('hook');
        },
      );
      expect((await client.analyze('hello')).model, 'detoxify');
      expect(called, 2);
    });

    test('is given a time limit of more than zero', () {
      for (final limit in [Duration.zero, const Duration(milliseconds: -1)]) {
        expect(
            () => Detoxify(
                environment: const {}, cache: _MapStore(), cacheTimeout: limit),
            throwsArgumentError);
      }
    });

    test('works in client mode, and never holds a publishable key', () async {
      final api = await _Api.start();
      final store = _MapStore();
      const publishableKey = 'dtxp_a-publishable-key';
      final client = _client(api, store, publishableKey: publishableKey);
      expect(client.mode, DetoxifyMode.client);
      await client.analyze('hello');
      await client.analyze('hello');
      expect(api.texts, ['hello']);
      expect(jsonEncode(store.entries), isNot(contains('dtxp_')));
    });

    test('is not asked for a publishable key', () async {
      final api = await _Api.start();
      final store = _MapStore();
      final client = Detoxify(
          baseUrl: api.url,
          apiKey: 'dtx_key',
          environment: const {},
          cache: store,
          maxRetries: 0);
      addTearDown(() => client.close(force: true));
      // The stand-in answers scores, which is not a key; what matters is the store.
      await expectLater(client.createPublishableKey(), throwsA(anything));
      expect(store.gets, isEmpty);
      expect(store.sets, isEmpty);
    });
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:detoxify_sh/src/client.dart' show resolveMode;
import 'package:test/test.dart';

import 'device_keys.dart';

const _okBody = {
  'model': 'detoxify',
  'scores': {
    'toxicity': 0.1,
    'severe_toxicity': 0.1,
    'obscene': 0.1,
    'threat': 0.1,
    'insult': 0.1,
    'identity_attack': 0.1,
  },
};

typedef _Response = ({int status, Object? body, Map<String, String> headers});

_Response _ok() => (status: 200, body: _okBody, headers: const {});

_Response _oneScore(double toxicity) => (
      status: 200,
      body: {
        'model': 'textdetox',
        'scores': {'toxicity': toxicity}
      },
      headers: const {},
    );

_Response _invalid() => (
      status: 400,
      body: {
        'error': {'code': 'invalid_request', 'message': 'No.'}
      },
      headers: const {},
    );

_Response _expired() => (
      status: 401,
      body: {
        'error': {'code': 'publishable_key_expired', 'message': 'Expired.'}
      },
      headers: const {},
    );

/// The code of the configuration error making or using a client throws, or what happened
/// instead.
Future<Object?> _refusal(FutureOr<Object?> Function() act) async {
  try {
    await act();
  } on DetoxifyException catch (error) {
    expect(error.runtimeType, DetoxifyException);
    expect(error.status, isNull);
    return error.code;
  }
  return 'no error';
}

/// A real server on a free port that answers each request with the next response (the last
/// repeating) and records the texts and headers it was sent. Tests use it rather than a stub
/// `HttpClient`, so what they check is what goes over the wire.
class _Api {
  _Api._(this._server, this._responses);

  static Future<_Api> start(List<_Response Function()> responses) async {
    final api = _Api._(
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0), responses);
    api._server.listen(api._serve);
    addTearDown(() => api._server.close(force: true));
    return api;
  }

  final HttpServer _server;
  final List<_Response Function()> _responses;
  final texts = <String>[];
  final bodies = <Map<String, Object?>>[];
  final authorizations = <String?>[];
  final proofs = <String?>[];
  final paths = <String>[];
  final methods = <String>[];
  final rawBodies = <String>[];
  final contentTypes = <String?>[];

  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> _serve(HttpRequest request) async {
    final raw = await utf8.decoder.bind(request).join();
    // A request for a result has no body at all.
    final body = raw.isEmpty
        ? const <String, Object?>{}
        : jsonDecode(raw) as Map<String, Object?>;
    methods.add(request.method);
    rawBodies.add(raw);
    contentTypes.add(request.headers.value(HttpHeaders.contentTypeHeader));
    // A request to mint has no text; it is recorded as an empty one, to keep the count.
    texts.add(body['text'] as String? ?? '');
    bodies.add(body);
    authorizations.add(request.headers.value(HttpHeaders.authorizationHeader));
    proofs.add(request.headers.value('dpop'));
    paths.add(request.uri.path);
    final planned = _responses[texts.length > _responses.length
        ? _responses.length - 1
        : texts.length - 1]();
    request.response.statusCode = planned.status;
    planned.headers.forEach(request.response.headers.set);
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(planned.body));
    await request.response.close();
  }
}

Detoxify _client(
  _Api api, {
  String? apiKey,
  bool useEnvironmentKey = true,
  Map<String, String> environment = const {},
  CacheOptions? cache = const CacheOptions(),
  List<Duration>? delays,
  int maxRetries = 2,
  String? model,
}) {
  final client = Detoxify(
    apiKey: apiKey,
    model: model,
    useEnvironmentKey: useEnvironmentKey,
    environment: environment,
    baseUrl: api.url,
    cache: cache,
    maxRetries: maxRetries,
    sleep: (delay) async => delays?.add(delay),
  );
  addTearDown(() => client.close(force: true));
  return client;
}

_Response _accepted() => (
      status: 202,
      body: {
        'id': 'a' * 64,
        'status': 'pending',
        'environment': 'production',
      },
      headers: const {},
    );

_Response _pending() => (
      status: 200,
      body: {'id': 'abc', 'status': 'pending'},
      headers: const {},
    );

void main() {
  group('asynchronous calls', () {
    test('never answer submit from the cache, and never fill it', () async {
      final api = await _Api.start([_ok, _accepted, _accepted, _accepted, _ok]);
      final client = _client(api, apiKey: 'dtx_test');

      // A result in the cache is not an answer to submit: the call must reach the API.
      await client.analyze('hello');
      await client.submit('hello', environment: 'production');
      await client.submit('hello', environment: 'production');
      // And a submission is not a result: analyze of a text only submitted still asks.
      await client.submit('another', environment: 'production');
      await client.analyze('another');

      expect([for (final body in api.bodies) body['environment']],
          [null, 'production', 'production', 'production', null]);
      expect(api.texts, ['hello', 'hello', 'hello', 'another', 'another']);
    });

    test('never answer submit from a store, and never fill it', () async {
      final api = await _Api.start([_accepted]);
      final store = _MapStore();
      final client = Detoxify(
          apiKey: 'dtx_test',
          baseUrl: api.url,
          cache: store,
          environment: const {});
      addTearDown(() => client.close(force: true));

      expect(
          await client.submit('hello', environment: 'production'),
          Submission(
              id: 'a' * 64, status: 'pending', environment: 'production'));
      expect(store.calls, isEmpty);
    });

    test('send a GET with no body and no content type for a result', () async {
      final api = await _Api.start([_pending]);
      final client = _client(api, apiKey: 'dtx_test');

      expect(await client.getResult('abc'), const PendingResult(id: 'abc'));
      expect(api.methods, ['GET']);
      expect(api.paths, ['/v1/results/abc']);
      expect(api.rawBodies, ['']);
      expect(api.contentTypes, [null]);
      expect(api.authorizations, ['Bearer dtx_test']);
    });

    test('escape every byte of an id that could mean something in a path',
        () async {
      final api = await _Api.start([_pending]);
      final client = _client(api, apiKey: 'dtx_test');
      late final String sent;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        sent = request.uri.toString();
        request.response.write(jsonEncode(_pending().body));
        await request.response.close();
      });
      final direct = Detoxify(
          apiKey: 'dtx_test',
          baseUrl: 'http://127.0.0.1:${server.port}',
          environment: const {});
      addTearDown(() => direct.close(force: true));

      await direct.getResult("a/b c?é!*'()-._~");
      expect(sent, '/v1/results/a%2Fb%20c%3F%C3%A9%21%2A%27%28%29-._~');
      await client.getResult('../analyze');
      expect(api.paths, ['/v1/results/..%2Fanalyze']);
    });

    test('read each kind of result', () async {
      final api = await _Api.start([
        () => (
              status: 200,
              body: {'id': 'abc', 'status': 'completed', 'result': _okBody},
              headers: const <String, String>{},
            ),
        () => (
              status: 200,
              body: {
                'id': 'abc',
                'status': 'failed',
                'error': {'code': 'analysis_timeout', 'message': 'Too slow.'}
              },
              headers: const <String, String>{},
            ),
      ]);
      final client = _client(api, apiKey: 'dtx_test');

      final completed = await client.getResult('abc');
      expect(completed, isA<CompletedResult>());
      expect(completed.status, 'completed');
      expect((completed as CompletedResult).result.scores.toxicity, 0.1);
      final failed = await client.getResult('abc');
      expect(
          failed,
          const FailedResult(
              id: 'abc', code: 'analysis_timeout', message: 'Too slow.'));
      expect(failed.toJson(), {
        'id': 'abc',
        'status': 'failed',
        'error': {'code': 'analysis_timeout', 'message': 'Too slow.'}
      });
    });

    test('refuse a call that names no environment or no id, before sending',
        () async {
      final api = await _Api.start([_accepted]);
      final client = _client(api, apiKey: 'dtx_test');

      await expectLater(
          client.submit('hello', environment: ''), throwsArgumentError);
      await expectLater(
          client.submitLarge('hello', environment: ''), throwsArgumentError);
      await expectLater(client.getResult(''), throwsArgumentError);
      await expectLater(client.waitForResult(''), throwsArgumentError);
      await expectLater(
          client.submit('hello', environment: 'production', model: ''),
          throwsA(isA<DetoxifyException>()
              .having((e) => e.code, 'code', 'invalid_configuration')));
      expect(api.texts, isEmpty);
    });

    test(
        'wait through the sleep it was given, and say how long when it gives up',
        () async {
      final api = await _Api.start([_pending]);
      final delays = <Duration>[];
      final client = _client(api, apiKey: 'dtx_test', delays: delays);

      await expectLater(
          client.waitForResult('abc', timeout: const Duration(seconds: 1)),
          throwsA(isA<DetoxifyException>()
              .having((e) => e.runtimeType, 'class', DetoxifyException)
              .having((e) => e.code, 'code', 'wait_timeout')
              .having((e) => e.status, 'status', isNull)
              .having((e) => e.message, 'message', contains('0.5 seconds'))));
      expect(delays, [const Duration(milliseconds: 500)]);
      expect(api.methods, ['GET', 'GET']);

      delays.clear();
      await expectLater(
          client.waitForResult('abc', timeout: const Duration(seconds: 2)),
          throwsA(isA<DetoxifyException>().having(
              (e) => e.message, 'message', contains('after 1.5 seconds'))));
      // With no time at all it asks once and waits for nothing.
      delays.clear();
      await expectLater(
          client.waitForResult('abc', timeout: Duration.zero),
          throwsA(isA<DetoxifyException>().having(
              (e) => e.message, 'message', contains('after 0 seconds'))));
      expect(delays, isEmpty);
    });

    test('are a server\'s: client mode refuses them before sending', () async {
      final api = await _Api.start([_accepted]);
      final client = Detoxify(
          publishableKey: 'dtxp_test', baseUrl: api.url, environment: const {});
      addTearDown(() => client.close(force: true));

      for (final call in <Future<Object?> Function()>[
        () => client.submit('hello', environment: 'production'),
        () => client.submitLarge('hello', environment: 'production'),
        () => client.getResult('abc'),
        () => client.waitForResult('abc'),
      ]) {
        expect(await _refusal(call), 'invalid_configuration');
      }
      expect(api.texts, isEmpty);
    });
  });

  group('Detoxify', () {
    test(
        'calls the production API by default, and trims a trailing slash from another',
        () async {
      final production = Detoxify(environment: const {});
      addTearDown(production.close);
      expect(production.baseUrl, 'https://api.detoxify.sh');
      final api = await _Api.start([_ok]);
      final client = Detoxify(baseUrl: '${api.url}//', environment: const {});
      addTearDown(client.close);
      await client.analyze('hi');
      expect(api.paths, ['/v1/analyze']);
    });

    test(
        'reads the key from the environment unless one is given or it is told not to',
        () async {
      final api = await _Api.start([_ok]);
      const environment = {'DETOXIFY_API_KEY': 'dtx_from_env'};
      for (final client in [
        _client(api, environment: environment, cache: null),
        _client(api,
            environment: environment, apiKey: 'dtx_given', cache: null),
        _client(api,
            environment: environment, useEnvironmentKey: false, cache: null),
        _client(api, environment: environment, apiKey: '', cache: null),
        _client(api, environment: const {'DETOXIFY_API_KEY': ''}, cache: null),
      ]) {
        await client.analyze('hi');
      }
      expect(api.authorizations,
          ['Bearer dtx_from_env', 'Bearer dtx_given', null, null, null]);
    });

    test('says which client it is', () {
      expect(
          Detoxify.userAgent,
          matches(RegExp(r'^detoxify-sh-dart/' +
              RegExp.escape(packageVersion) +
              r' \(dart/\d+\.\d+\.\d+')));
    });

    test('refuses settings that make no sense when the client is made', () {
      expect(() => Detoxify(maxRetries: -1), throwsArgumentError);
      expect(() => Detoxify(timeout: Duration.zero), throwsArgumentError);
      expect(() => Detoxify(cache: const CacheOptions(maxSize: -1)),
          throwsArgumentError);
      expect(() => Detoxify(cache: const CacheOptions(maxAge: Duration.zero)),
          throwsArgumentError);
    });

    test('keeps the network failure as the cause', () async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      final client = Detoxify(baseUrl: 'http://127.0.0.1:$port', maxRetries: 0);
      addTearDown(client.close);

      await expectLater(
        client.analyze('hi'),
        throwsA(isA<NetworkException>()
            .having((e) => e.cause, 'cause', isA<SocketException>())
            .having((e) => e.code, 'code', isNull)),
      );
    });

    test('reads Retry-After as an HTTP date too', () async {
      final delays = <Duration>[];
      final api = await _Api.start([
        () => (
              status: 429,
              body: {
                'error': {'code': 'rate_limited', 'message': 'Slow.'}
              },
              headers: {
                'retry-after': HttpDate.format(
                    DateTime.now().add(const Duration(seconds: 5)))
              },
            ),
        _ok,
      ]);
      await _client(api, delays: delays).analyze('hi');
      expect(delays.single.inSeconds, inInclusiveRange(4, 6));
    });

    test('names the class and code in its string form, and never the key',
        () async {
      final api = await _Api.start([
        () => (
              status: 401,
              body: {
                'error': {'code': 'unauthorized', 'message': 'Bad key.'}
              },
              headers: const {},
            ),
      ]);
      final error = await _client(api, apiKey: 'dtx_secret_key')
          .analyze('hi')
          .then<Object?>((_) => null, onError: (Object e) => e);
      expect(error, isA<AuthenticationException>());
      expect('$error',
          'AuthenticationException (unauthorized, HTTP 401): Bad key.');
      expect('$error', isNot(contains('dtx_secret_key')));
    });

    test('accepts scores of exactly 0 or 1, which JSON may send as integers',
        () async {
      final api = await _Api.start([
        () => (
              status: 200,
              body: {
                'model': 'detoxify',
                'scores': {
                  'toxicity': 1,
                  'severe_toxicity': 0,
                  'obscene': 0,
                  'threat': 0,
                  'insult': 0,
                  'identity_attack': 0,
                },
              },
              headers: const {},
            ),
      ]);
      final result = await _client(api).analyze('hi');
      expect(result.scores.toxicity, 1.0);
      expect(result.scores.identityAttack, 0.0);
    });
  });

  group('a model', () {
    test('is read by one rule: toxicity, and whichever others the answer has',
        () async {
      _Response original(Map<String, Object?> scores) => (
            status: 200,
            body: {'model': 'detoxify', 'scores': scores},
            headers: const {},
          );
      final api = await _Api.start([
        () => original({'toxicity': 0.4}),
        () => original({'insult': 0.7}),
      ]);
      final client = _client(api, cache: null, maxRetries: 0);

      expect(
          await client.analyze('hi'),
          const AnalyzeResult(
              model: 'detoxify', scores: Scores(toxicity: 0.4)));
      await expectLater(
          client.analyze('hi'),
          throwsA(isA<DetoxifyException>()
              .having((error) => error.code, 'code', 'unexpected_response')));
    });

    test(
        'is taken for every call, which a call may replace, and refused when it is not a name',
        () async {
      final api = await _Api.start([() => _oneScore(0.9)]);
      final client = _client(api, cache: null, model: 'textdetox');

      expect(client.model, 'textdetox');
      expect(_client(api).model, isNull);
      await client.analyze('hi');
      await client.analyze('hi', model: 'another');
      await client.analyzeSegments('hi', model: 'a-third');
      expect(api.bodies, [
        {'text': 'hi', 'model': 'textdetox'},
        {'text': 'hi', 'model': 'another'},
        {'text': 'hi', 'model': 'a-third'},
      ]);
      expect(
          await _refusal(() => Detoxify(model: '')), 'invalid_configuration');
      expect(await _refusal(() => client.analyze('hi', model: '')),
          'invalid_configuration');
      expect(api.bodies, hasLength(3));
    });

    test('with one score leaves the others null, and out of its JSON',
        () async {
      final api = await _Api.start([() => _oneScore(0.9)]);
      final result = await _client(api).analyze('hi', model: 'textdetox');

      expect(result.model, 'textdetox');
      expect(result.scores.toxicity, 0.9);
      expect(result.scores.severeToxicity, isNull);
      expect(result.scores.obscene, isNull);
      expect(result.scores.threat, isNull);
      expect(result.scores.insult, isNull);
      expect(result.scores.identityAttack, isNull);
      expect(result.toJson(), {
        'model': 'textdetox',
        'scores': {'toxicity': 0.9}
      });
      expect(result.scores, const Scores(toxicity: 0.9));
      expect(result.scores, isNot(const Scores(toxicity: 0.9, insult: 0.1)));
    });

    test('with a seventh score has it, the highest among segments', () async {
      _Response seven(double sexualExplicit) => (
            status: 200,
            body: {
              'model': 'unbiased',
              'scores': {
                ...(_okBody['scores']! as Map<String, double>),
                'sexual_explicit': sexualExplicit,
              },
            },
            headers: const {},
          );
      final api = await _Api.start([() => seven(0.2), () => seven(0.7), _ok]);
      final client = _client(api, cache: null, model: 'unbiased');
      // Longer than the model takes at once, so it is sent as two segments.
      final result = await client.analyze('${'a' * 1500} ${'b' * 1500}');

      expect(api.texts, hasLength(2));
      expect(result.scores.sexualExplicit, 0.7);
      expect(result.toJson()['scores'], {
        'toxicity': 0.1,
        'severe_toxicity': 0.1,
        'obscene': 0.1,
        'threat': 0.1,
        'insult': 0.1,
        'identity_attack': 0.1,
        'sexual_explicit': 0.7,
      });
      expect((result.toJson()['scores']! as Map).keys.last, 'sexual_explicit');
      // The default model is not asked for it.
      expect(
          (await client.analyze('hi', model: 'detoxify')).scores.sexualExplicit,
          isNull);
    });

    test(
        "splits at its own limit, and analyze returns the highest of each score the first segment has",
        () async {
      _Response scores(Map<String, double> scores) => (
            status: 200,
            body: {'model': 'a-later-model', 'scores': scores},
            headers: const {},
          );
      final text = '${'First part. ' * 100}${'Second part. ' * 100}';

      expect(text.length, greaterThan(maxTextLengths['textdetox']!));
      expect(text.length, lessThan(maxTextLength));
      final api = await _Api.start([
        () => _oneScore(0.2),
        () => _oneScore(0.9),
        // A model unknown here is split where the default is: not at all.
        () => scores({'toxicity': 0.3}),
        // No model named: the default's limit too.
        _ok,
      ]);
      final client = _client(api, model: 'textdetox');

      expect((await client.analyze(text)).toJson(), {
        'model': 'textdetox',
        'scores': {'toxicity': 0.9}
      });
      expect(api.texts, hasLength(2));
      expect(api.texts.join(), text);
      expect(api.texts.map((segment) => segment.length),
          everyElement(lessThanOrEqualTo(maxTextLengths['textdetox']!)));
      await client.analyze(text, model: 'a-later-model');
      await _client(api).analyze(text);
      expect(api.texts.skip(2), [text, text]);

      // A score only some segments have: the first segment decides which there are.
      final mixed = await _Api.start([
        () => scores({'toxicity': 0.2, 'insult': 0.4}),
        () => scores({'toxicity': 0.9, 'threat': 0.8}),
      ]);
      final long = '${'a' * (maxTextLength - 1)}. ${'b' * 10}';

      expect(
          (await _client(mixed).analyze(long, model: 'a-later-model')).toJson(),
          {
            'model': 'a-later-model',
            'scores': {'toxicity': 0.9, 'insult': 0.4}
          });
    });
  });

  group('client mode', () {
    Detoxify inApp(
      _Api api, {
      String? publishableKey,
      PublishableKeyProvider? publishableKeyProvider,
      DeviceKey? deviceKey,
      Map<String, String> environment = const {},
    }) {
      final client = Detoxify(
        mode: DetoxifyMode.client,
        publishableKey: publishableKey,
        publishableKeyProvider: publishableKeyProvider,
        deviceKey: deviceKey,
        environment: environment,
        baseUrl: api.url,
        cache: null,
        sleep: (_) async {},
      );
      addTearDown(() => client.close(force: true));
      return client;
    }

    test('is server on the Dart VM unless asked for', () {
      // These tests run on the VM, where there is no dart:ui.
      expect(DetoxifyMode.platformDefault, DetoxifyMode.server);
      final client = Detoxify(environment: const {});
      addTearDown(client.close);
      expect(client.mode, DetoxifyMode.server);
    });

    test('is what a publishable key, a provider or a device key means', () {
      for (final client in [
        Detoxify(publishableKey: 'dtxp_app'),
        Detoxify(publishableKeyProvider: () => 'dtxp_app'),
        Detoxify(deviceKey: newDeviceKey()),
      ]) {
        addTearDown(client.close);
        expect(client.mode, DetoxifyMode.client);
      }
    });

    test('the mode given always wins', () {
      const server = DetoxifyMode.server, client = DetoxifyMode.client;
      for (final platform in DetoxifyMode.values) {
        for (final credential in [false, true]) {
          for (final mode in DetoxifyMode.values) {
            expect(
                resolveMode(mode,
                    clientCredential: credential, platformDefault: platform),
                mode);
          }
        }
        expect(
            resolveMode(null,
                clientCredential: true, platformDefault: platform),
            client);
        expect(
            resolveMode(null,
                clientCredential: false, platformDefault: platform),
            platform);
      }
      expect(resolveMode(null, clientCredential: false), server);
    });

    group('where the platform default is client, as in a Flutter app', () {
      // What the constructor does with no mode and no client-mode option, there.
      final mode = resolveMode(null,
          clientCredential: false, platformDefault: DetoxifyMode.client);

      test('the environment is not read and nothing can be minted', () async {
        final api = await _Api.start([_ok]);
        final client = Detoxify(
          mode: mode,
          environment: const {'DETOXIFY_API_KEY': 'dtx_from_env'},
          baseUrl: api.url,
          cache: null,
        );
        addTearDown(() => client.close(force: true));
        expect(client.mode, DetoxifyMode.client);
        await client.analyze('hi');
        expect(api.authorizations, [null]);
        expect(await _refusal(client.createPublishableKey),
            'invalid_configuration');
      });

      test('an API key is refused', () async {
        expect(await _refusal(() => Detoxify(mode: mode, apiKey: 'dtx_k')),
            'invalid_configuration');
        expect(
            await _refusal(() => Detoxify(mode: mode, publishableKey: 'dtx_k')),
            'invalid_configuration');
      });

      test('server mode can still be asked for', () {
        expect(
            resolveMode(DetoxifyMode.server,
                clientCredential: false, platformDefault: DetoxifyMode.client),
            DetoxifyMode.server);
      });
    });

    test('sends the publishable key, and never reads the environment',
        () async {
      final api = await _Api.start([_ok]);
      const environment = {'DETOXIFY_API_KEY': 'dtx_from_env'};
      await inApp(api, publishableKey: 'dtxp_app', environment: environment)
          .analyze('hi');
      await inApp(api, environment: environment).analyze('hi');
      expect(api.authorizations, ['Bearer dtxp_app', null]);
      expect(api.proofs, [null, null]);
    });

    test('refuses a key in the wrong place, before anything is sent', () async {
      Future<String> provider() async => 'dtxp_k';
      final refused = <Object? Function()>[
        () => Detoxify(mode: DetoxifyMode.client, apiKey: 'dtx_secret_value'),
        // Any API key at all, whatever it looks like.
        () => Detoxify(mode: DetoxifyMode.client, apiKey: 'secret_value'),
        () => Detoxify(
            mode: DetoxifyMode.client, publishableKey: 'dtx_secret_value'),
        () => Detoxify(mode: DetoxifyMode.client, publishableKey: ''),
        () => Detoxify(apiKey: 'dtxp_secret_value'),
        () => Detoxify(
            environment: const {'DETOXIFY_API_KEY': 'dtxp_secret_value'}),
        () => Detoxify(apiKey: 'dtx_k', publishableKey: 'dtxp_secret_value'),
        () => Detoxify(apiKey: 'dtx_k', publishableKeyProvider: provider),
        () => Detoxify(apiKey: 'dtx_k', deviceKey: newDeviceKey()),
        // Server mode asked for by name still refuses what only client mode takes.
        () => Detoxify(
            mode: DetoxifyMode.server, publishableKey: 'dtxp_secret_value'),
        () => Detoxify(
            mode: DetoxifyMode.server, publishableKeyProvider: provider),
        () => Detoxify(mode: DetoxifyMode.server, deviceKey: newDeviceKey()),
        () => Detoxify(
            mode: DetoxifyMode.server,
            apiKey: 'dtx_k',
            publishableKey: 'dtxp_secret_value'),
      ];
      for (final (index, make) in refused.indexed) {
        Object? error;
        try {
          make();
        } on DetoxifyException catch (thrown) {
          error = thrown;
        }
        expect(error, isA<DetoxifyException>(), reason: 'setup $index');
        expect((error! as DetoxifyException).code, 'invalid_configuration');
        expect((error as DetoxifyException).status, isNull);
        // The refused key is never part of the error.
        expect('$error', isNot(contains('secret_value')));
      }
    });

    test('cannot mint', () async {
      final api = await _Api.start([_ok]);
      final client = inApp(api, publishableKey: 'dtxp_app');
      expect(
          await _refusal(client.createPublishableKey), 'invalid_configuration');
      expect(api.texts, isEmpty);
    });

    test(
        'fetches a key once for calls made together, and keeps it for later ones',
        () async {
      final api = await _Api.start([_ok]);
      var fetches = 0;
      final client = inApp(api, publishableKeyProvider: () async {
        fetches += 1;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        return 'dtxp_$fetches';
      });

      await Future.wait(
          [client.analyze('a'), client.analyze('b'), client.analyze('c')]);
      await client.analyze('d');

      expect(fetches, 1);
      expect(api.authorizations, List.filled(4, 'Bearer dtxp_1'));
    });

    test('replaces an expired key once for calls that find it expired together',
        () async {
      late final _Api api;
      api = await _Api.start([
        () => api.authorizations.last == 'Bearer dtxp_1' ? _expired() : _ok(),
      ]);
      var fetches = 0;
      final client =
          inApp(api, publishableKeyProvider: () => 'dtxp_${fetches += 1}');

      await Future.wait(
          [client.analyze('a'), client.analyze('b'), client.analyze('c')]);

      expect(fetches, 2);
      expect(api.authorizations.where((sent) => sent == 'Bearer dtxp_2'),
          hasLength(3));
    });

    test('uses a key it is given until it expires, then the provider',
        () async {
      final api = await _Api.start([_expired, _ok]);
      var fetches = 0;
      final client = inApp(api,
          publishableKey: 'dtxp_first',
          publishableKeyProvider: () => 'dtxp_fetched_${fetches += 1}');

      await client.analyze('a');
      await client.analyze('b');

      expect(fetches, 1);
      expect(api.authorizations, [
        'Bearer dtxp_first',
        'Bearer dtxp_fetched_1',
        'Bearer dtxp_fetched_1'
      ]);
    });

    test('refuses an API key its provider returns, without sending it',
        () async {
      final api = await _Api.start([_ok]);
      final client = inApp(api,
          publishableKeyProvider: () => 'dtx_leaked_from_the_server');
      Object? error;
      try {
        await client.analyze('hi');
      } on DetoxifyException catch (thrown) {
        error = thrown;
      }
      expect((error! as DetoxifyException).code, 'invalid_configuration');
      expect('$error', isNot(contains('leaked')));
      expect(api.texts, isEmpty);
    });

    test('passes on what its provider throws, and asks again next time',
        () async {
      final api = await _Api.start([_ok]);
      for (final failure in <FutureOr<String> Function()>[
        // Thrown at once, and thrown later: neither is kept.
        () => throw StateError('your server said no'),
        () async => throw StateError('your server said no'),
      ]) {
        var fail = true;
        final client = inApp(api,
            publishableKeyProvider: () => fail ? failure() : 'dtxp_ok');

        await expectLater(
            client.analyze('hi'),
            throwsA(isA<StateError>()
                .having((e) => e.message, 'message', 'your server said no')));
        fail = false;
        await client.analyze('hi');
      }
      expect(api.authorizations, ['Bearer dtxp_ok', 'Bearer dtxp_ok']);
    });

    test('raises an expired fixed key as an AuthenticationException', () async {
      final api = await _Api.start([_expired]);
      await expectLater(inApp(api, publishableKey: 'dtxp_fixed').analyze('hi'),
          throwsA(isA<AuthenticationException>()));
      expect(api.texts, hasLength(1));
    });
  });

  group('minting', () {
    test('needs an API key', () async {
      final api = await _Api.start([_ok]);
      final client = _client(api);
      expect(
          await _refusal(client.createPublishableKey), 'invalid_configuration');
      expect(api.texts, isEmpty);
    });

    test('returns the key, which its string form does not show', () async {
      final api = await _Api.start([
        () => (
              status: 200,
              body: {
                'id': 'pk_1',
                'publishable_key': 'dtxp_minted_value',
                'expires_at': '2030-01-01T00:10:00.000Z',
                'allowed_origins': ['https://app.example.com'],
                'device_key': null,
                'max_units': 200,
                'label': null,
              },
              headers: const {},
            ),
      ]);
      final client = _client(api, apiKey: 'dtx_k');
      final minted = await client.createPublishableKey(
          expiresIn: const Duration(minutes: 10),
          allowedOrigins: ['https://app.example.com'],
          maxUnits: 200);
      // Never from the cache: a second key is a second request.
      await client.createPublishableKey(expiresIn: const Duration(minutes: 10));

      expect(minted.key, 'dtxp_minted_value');
      expect(minted.allowedOrigins, ['https://app.example.com']);
      expect(minted.maxUnits, 200);
      expect(minted.deviceKey, isNull);
      expect(DateTime.parse(minted.expiresAt).isUtc, isTrue);
      expect('$minted', isNot(contains('minted_value')));
      expect(api.paths, ['/v1/publishable-keys', '/v1/publishable-keys']);
      expect(api.authorizations, ['Bearer dtx_k', 'Bearer dtx_k']);
    });
  });

  group('a device key', () {
    test('has the thumbprint RFC 7638 gives its public key', () {
      // The P-256 key of RFC 7517's appendix A.1, with its thumbprint computed apart.
      const x = 'MKBCTNIcKUSDii11ySs3526iDZ8AiTo7Tu6KPAqv7D4';
      const y = '4Etl6SRW2YiLUrN5vfvVHuhp7x8PxltmWWlbbM4IFyM';
      final device =
          DeviceKey.fromBase64Url(x: x, y: y, sign: (_) => Uint8List(64));
      expect(device.thumbprint, 'cn-I_WNMClehiVp51i_0VpOENW1upEerA8sEam5hn-s');
      expect(device.publicJwk, {'kty': 'EC', 'crv': 'P-256', 'x': x, 'y': y});
      expect(
          DeviceKey(
              x: base64Url.decode('$x='),
              y: base64Url.decode('$y='),
              sign: (_) => Uint8List(64)).thumbprint,
          device.thumbprint);
      expect(newDeviceKey().thumbprint, isNot(newDeviceKey().thumbprint));
    });

    test('is refused if its coordinates are not those of a P-256 key', () {
      Uint8List sign(Uint8List _) => Uint8List(64);
      expect(() => DeviceKey(x: Uint8List(33), y: Uint8List(32), sign: sign),
          throwsArgumentError);
      expect(() => DeviceKey(x: Uint8List(32), y: Uint8List(48), sign: sign),
          throwsArgumentError);
      expect(() => DeviceKey.fromBase64Url(x: 'not base64!', y: '', sign: sign),
          throwsArgumentError);
    });

    test('signs nothing without a publishable key', () async {
      final api = await _Api.start([_ok]);
      var signed = 0;
      final device = DeviceKey(
          x: Uint8List(32),
          y: Uint8List(32),
          sign: (_) {
            signed += 1;
            return Uint8List(64);
          });
      final client = Detoxify(
          mode: DetoxifyMode.client, deviceKey: device, baseUrl: api.url);
      addTearDown(() => client.close(force: true));
      await client.analyze('hi');
      expect(api.proofs, [null]);
      expect(signed, 0);
    });

    test(
        'signs header.payload, and sends what it is given back as the third part',
        () async {
      final api = await _Api.start([_ok]);
      final signedData = <String>[];
      final signature = Uint8List.fromList(List.generate(64, (i) => i));
      final device = DeviceKey(
          x: Uint8List(32),
          y: Uint8List(32),
          // Not a future: a signer may answer at once.
          sign: (data) {
            signedData.add(utf8.decode(data));
            return signature;
          });
      final client = Detoxify(
          mode: DetoxifyMode.client,
          publishableKey: 'dtxp_app',
          deviceKey: device,
          baseUrl: '${api.url}/',
          cache: null);
      addTearDown(() => client.close(force: true));
      await client.analyze('hi');
      await client.analyze('hi');

      final parts = api.proofs.first!.split('.');
      Map<String, Object?> decoded(String part) =>
          jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(part))))
              as Map<String, Object?>;
      expect(signedData.first, '${parts[0]}.${parts[1]}');
      expect(base64Url.decode(base64Url.normalize(parts[2])), signature);
      expect(api.proofs.first, isNot(contains('=')));
      expect(decoded(parts[0]),
          {'typ': 'dpop+jwt', 'alg': 'ES256', 'jwk': device.publicJwk});
      final payload = decoded(parts[1]);
      expect(
          payload.keys, unorderedEquals(['jti', 'htm', 'htu', 'iat', 'ath']));
      expect(payload['htm'], 'POST');
      expect(payload['htu'], '${api.url}/v1/analyze');
      // The SHA-256 of 'dtxp_app', base64url.
      expect(payload['ath'], 'GUV3EBaqKG-dFFmyZosCFoRaONk---dbzNNbxXIG3No');
      expect(payload['iat'],
          closeTo(DateTime.now().millisecondsSinceEpoch / 1000, 5));
      // A proof of its own for each request.
      expect(api.proofs.toSet(), hasLength(2));
    });

    test('refuses a signature that is not r then s, such as DER', () async {
      final api = await _Api.start([_ok]);
      for (final signature in [
        Uint8List.fromList([0x30, 0x45, ...List.filled(69, 1)]),
        Uint8List(32),
      ]) {
        final client = Detoxify(
            mode: DetoxifyMode.client,
            publishableKey: 'dtxp_app',
            deviceKey: DeviceKey(
                x: Uint8List(32), y: Uint8List(32), sign: (_) => signature),
            baseUrl: api.url);
        addTearDown(() => client.close(force: true));
        expect(await _refusal(() => client.analyze('hi')),
            'invalid_configuration');
      }
      expect(api.texts, isEmpty);
    });

    test('passes on what its signer throws', () async {
      final api = await _Api.start([_ok]);
      final client = Detoxify(
          mode: DetoxifyMode.client,
          publishableKey: 'dtxp_app',
          deviceKey: DeviceKey(
              x: Uint8List(32),
              y: Uint8List(32),
              sign: (_) => throw StateError('the key store is locked')),
          baseUrl: api.url);
      addTearDown(() => client.close(force: true));
      await expectLater(client.analyze('hi'), throwsStateError);
      expect(api.texts, isEmpty);
    });
  });

  group('the cache', () {
    test('answers the same text again from memory, by default', () async {
      final api = await _Api.start([_ok]);
      final client = _client(api);
      final first = await client.analyze('hi');
      final second = await client.analyze('hi');
      expect(second, first);
      expect(api.texts, ['hi']);
    });

    test('calls the API for a different text', () async {
      final api = await _Api.start([_ok]);
      final client = _client(api);
      for (final text in ['hi', 'hi ', 'Hi']) {
        await client.analyze(text);
      }
      expect(api.texts, ['hi', 'hi ', 'Hi']);
    });

    test(
        "keeps each model's answer for a text apart, and no model's with the default's",
        () async {
      late final _Api api;
      api = await _Api.start([
        () => api.bodies.last['model'] == 'textdetox' ? _oneScore(0.9) : _ok(),
      ]);
      final client = _client(api);

      for (var round = 0; round < 2; round++) {
        expect((await client.analyze('hi')).model, 'detoxify');
        expect((await client.analyze('hi', model: 'textdetox')).scores,
            const Scores(toxicity: 0.9));
        expect((await client.analyze('hi', model: 'detoxify')).scores.toJson(),
            hasLength(6));
      }
      // A text that looks like a model and a text is still only a text.
      await client.analyze('9:textdetoxhi');

      expect(api.bodies, [
        {'text': 'hi'},
        {'text': 'hi', 'model': 'textdetox'},
        {'text': '9:textdetoxhi'},
      ]);
    });

    test('does not keep an error', () async {
      final api = await _Api.start([_invalid, _ok]);
      final client = _client(api);
      await expectLater(
          client.analyze('hi'), throwsA(isA<InvalidRequestException>()));
      await client.analyze('hi');
      await client.analyze('hi');
      expect(api.texts, ['hi', 'hi']);
    });

    test('does not share a call in flight: two at once both call the API',
        () async {
      final api = await _Api.start([_ok]);
      final client = _client(api);
      await Future.wait([client.analyze('hi'), client.analyze('hi')]);
      expect(api.texts, ['hi', 'hi']);
    });

    test('is off with null or maxSize 0', () async {
      for (final cache in [null, const CacheOptions(maxSize: 0)]) {
        final api = await _Api.start([_ok]);
        final client = _client(api, cache: cache);
        await client.analyze('hi');
        await client.analyze('hi');
        expect(api.texts, ['hi', 'hi'], reason: '$cache');
      }
    });

    test('follows the size and age it is given', () async {
      var now = Duration.zero;
      final api = await _Api.start([_ok]);
      final client = _client(api,
          cache: CacheOptions(
              maxSize: 1, maxAge: const Duration(seconds: 1), now: () => now));
      await client.analyze('a');
      await client.analyze('b');
      await client.analyze('a');
      now += const Duration(milliseconds: 999);
      await client.analyze('a');
      now += const Duration(milliseconds: 1);
      await client.analyze('a');
      expect(api.texts, ['a', 'b', 'a', 'a']);
    });
  });

  group('the package', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();

    test('is the version its pubspec says', () {
      expect(
          RegExp(r'^version: (\S+)$', multiLine: true)
              .firstMatch(pubspec)
              ?.group(1),
          packageVersion);
    });

    test(
        'depends on nothing, and its code imports only dart: and its own files',
        () {
      expect(
          pubspec, isNot(matches(RegExp(r'^dependencies:', multiLine: true))));
      for (final file
          in Directory('lib').listSync(recursive: true).whereType<File>()) {
        final imports =
            RegExp(r'''^(?:import|export) '([^']+)';''', multiLine: true)
                .allMatches(file.readAsStringSync())
                .map((match) => match.group(1)!);
        for (final target in imports) {
          expect(target, anyOf(startsWith('dart:'), isNot(contains(':'))),
              reason: file.path);
        }
      }
    });
  });
}

/// A store that keeps what it is given and notes every call made of it.
class _MapStore implements CacheStore {
  final calls = <String>[];
  final _kept = <String, String>{};

  @override
  String? get(String key) {
    calls.add('get');
    return _kept[key];
  }

  @override
  void set(String key, String value, int ttlSeconds) {
    calls.add('set');
    _kept[key] = value;
  }
}

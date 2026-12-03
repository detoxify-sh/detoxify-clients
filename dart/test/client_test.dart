import 'dart:convert';
import 'dart:io';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:test/test.dart';

const _okBody = {
  'model': 'original',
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

_Response _invalid() => (
      status: 400,
      body: {
        'error': {'code': 'invalid_request', 'message': 'No.'}
      },
      headers: const {},
    );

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
  final authorizations = <String?>[];
  final paths = <String>[];

  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> _serve(HttpRequest request) async {
    final body = jsonDecode(await utf8.decoder.bind(request).join())
        as Map<String, Object?>;
    texts.add(body['text'] as String);
    authorizations.add(request.headers.value(HttpHeaders.authorizationHeader));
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
}) {
  final client = Detoxify(
    apiKey: apiKey,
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

void main() {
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
                'model': 'original',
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

// Plays every case in conformance/cases.json against this client. The rules for a runner are at
// the top of that file. The server is started outside, by hand with
// `node ../conformance/server.mjs`, and given as DETOXIFY_CONFORMANCE_URL; without it, the
// cases are skipped.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:test/test.dart';

import 'device_keys.dart';

/// Whether an exception is of the class a case names, by the class itself rather than its name,
/// so a subclass of the wrong family cannot pass by being named alike.
final Map<String, bool Function(Object)> _isA = {
  'DetoxifyException': (e) => e is DetoxifyException,
  'InvalidRequestException': (e) => e is InvalidRequestException,
  'AuthenticationException': (e) => e is AuthenticationException,
  'PermissionDeniedException': (e) => e is PermissionDeniedException,
  'QuotaExceededException': (e) => e is QuotaExceededException,
  'AccountSuspendedException': (e) => e is AccountSuspendedException,
  'RateLimitException': (e) => e is RateLimitException,
  'ServiceUnavailableException': (e) => e is ServiceUnavailableException,
  'NetworkException': (e) => e is NetworkException,
};

Future<Object?> _getJson(HttpClient http, Uri uri,
    {String method = 'GET'}) async {
  final request = await http.openUrl(method, uri);
  final response = await request.close();
  return jsonDecode(await response.transform(utf8.decoder).join());
}

/// A port nothing listens on: bound, then released.
Future<int> _closedPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

void main() {
  final server = Platform.environment['DETOXIFY_CONFORMANCE_URL'];
  // Without a server there is nothing to play, and the cases may not be beside this package
  // either (as in the package on pub.dev), so they are not read.
  if (server == null) {
    test('conformance', skip: 'DETOXIFY_CONFORMANCE_URL is not set', () {});
    return;
  }
  final file =
      File.fromUri(Directory.current.uri.resolve('../conformance/cases.json'));
  final suite = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  final apiKey = suite['apiKey'] as String;
  final userAgent = RegExp(suite['userAgent'] as String);
  final cases = (suite['cases'] as List<Object?>).cast<Map<String, Object?>>();
  final http = HttpClient();

  tearDownAll(() => http.close(force: true));

  group('conformance', () {
    test("carries the API's longest text", () {
      expect(maxTextLength, suite['maxTextLength']);
      expect(maxTextLengths, suite['maxTextLengths']);
    });

    for (final entry in cases) {
      final name = entry['name'] as String;

      test(name, () async {
        final options = (entry['client'] as Map<String, Object?>?) ?? const {};
        final expected = entry['expect'] as Map<String, Object?>;
        final env = ((entry['env'] as Map<String, Object?>?) ?? const {})
            .cast<String, String>();
        final timeoutMs = options['timeoutMs'] as int?;
        final callModel =
            (entry['call'] as Map<String, Object?>?)?['model'] as String?;
        // The model in force: the call's, else the client's, else none, and then none is sent.
        final model = callModel ?? options['model'] as String?;
        // A case's text: its `text`, then each of its `repeat` runs.
        final text = (entry['text'] as String? ?? '') +
            ((entry['repeat'] as List<Object?>?) ?? const [])
                .cast<Map<String, Object?>>()
                .map((run) => (run['unit'] as String) * (run['times'] as int))
                .join();
        await _getJson(http, Uri.parse('$server/_requests/$name'),
            method: 'DELETE');

        final delays = <double>[];
        final keys =
            (options['publishableKeys'] as List<Object?>?)?.cast<String>();
        var keyFetches = 0;
        final deviceKey = options['deviceKey'] == true ? newDeviceKey() : null;
        final params = (entry['params'] as Map<String, Object?>?) ?? const {};
        // For submit and submitLarge; for getResult and waitForResult.
        final environment = entry['environment'] as String?;
        final resultId = entry['id'] as String?;
        final waitTimeoutMs = entry['waitTimeoutMs'] as int?;
        final baseUrl = entry['connect'] == 'refused'
            ? 'http://127.0.0.1:${await _closedPort()}'
            : '$server/case/$name';

        Object? outcome;
        try {
          // Making the client is part of the case: a setup the client refuses is its outcome.
          final client = Detoxify(
            // A case without a mode means server mode, except one that gives a publishable
            // key: there the mode is left unsaid, for the client to work out.
            mode: switch (options['mode']) {
              'client' => DetoxifyMode.client,
              'server' => DetoxifyMode.server,
              _ => options['publishableKey'] != null || keys != null
                  ? null
                  : DetoxifyMode.server,
            },
            apiKey: options['apiKey'] as String?,
            publishableKey: options['publishableKey'] as String?,
            publishableKeyProvider: keys == null
                ? null
                : () async => keys[min(keyFetches++, keys.length - 1)],
            deviceKey: deviceKey,
            model: options['model'] as String?,
            baseUrl: baseUrl,
            maxRetries: options['maxRetries'] as int? ?? 2,
            timeout: timeoutMs == null
                ? const Duration(seconds: 30)
                : Duration(milliseconds: timeoutMs),
            // The process's environment cannot be changed from Dart, so the case's is handed in.
            environment: env,
            splitLongTexts: options['splitLongTexts'] as bool? ?? true,
            sleep: (delay) async => delays.add(delay.inMicroseconds / 1e6),
          );
          addTearDown(() => client.close(force: true));

          switch (entry['method']) {
            case 'createPublishableKey':
              final expiresIn = params['expiresIn'] as int?;
              final minted = await client.createPublishableKey(
                expiresIn:
                    expiresIn == null ? null : Duration(seconds: expiresIn),
                allowedOrigins: (params['allowedOrigins'] as List<Object?>?)
                    ?.cast<String>(),
                deviceKey: params['deviceKey'] as String?,
                maxUnits: params['maxUnits'] as int?,
                label: params['label'] as String?,
              );
              outcome = {
                'id': minted.id,
                'key': minted.key,
                'expiresAt': minted.expiresAt,
                'allowedOrigins': minted.allowedOrigins,
                'deviceKey': minted.deviceKey,
                'maxUnits': minted.maxUnits,
                'label': minted.label,
              };
            case 'analyzeSegments':
              outcome = [
                for (final result
                    in await client.analyzeSegments(text, model: callModel))
                  result.toJson()
              ];
            case 'submit':
              outcome = (await client.submit(text,
                      environment: environment!, model: callModel))
                  .toJson();
            case 'submitLarge':
              outcome = [
                for (final submission in await client.submitLarge(text,
                    environment: environment!, model: callModel))
                  submission.toJson()
              ];
            case 'getResult':
              outcome = (await client.getResult(resultId!)).toJson();
            case 'waitForResult':
              outcome = (await (waitTimeoutMs == null
                      ? client.waitForResult(resultId!)
                      : client.waitForResult(resultId!,
                          timeout: Duration(milliseconds: waitTimeoutMs))))
                  .toJson();
            default:
              outcome = (await client.analyze(text, model: callModel)).toJson();
          }
        } on DetoxifyException catch (error) {
          outcome = error;
        }
        final secrets =
            [apiKey, options['publishableKey'] as String?, ...?keys].nonNulls;

        // The outcome is reduced to what the case states, then compared whole.
        final expectedError = expected['error'] as Map<String, Object?>?;
        if (expectedError == null) {
          expect(outcome, isNot(isA<DetoxifyException>()), reason: '$outcome');
          expect(
              outcome,
              equals(expected['results'] ??
                  expected['publishableKey'] ??
                  expected['submission'] ??
                  expected['submissions'] ??
                  expected['asyncResult'] ??
                  expected['result']));
        } else {
          expect(outcome, isA<DetoxifyException>(),
              reason: 'returned $outcome');
          final error = outcome as DetoxifyException;
          // 'Error' in a case's class is 'Exception' in Dart.
          final className = (expectedError['class'] as String).replaceFirst(
            RegExp(r'Error$'),
            'Exception',
          );
          expect(
              {
                'class': error.runtimeType.toString(),
                'isA': _isA[className]!(error),
                'code': error.code,
                'status': error.status,
                if (expectedError.containsKey('message'))
                  'message': error.message,
                'helpUrl': error.helpUrl,
                'details': error.details
                    ?.map((detail) =>
                        {'path': detail.path, 'message': detail.message})
                    .toList(),
                'retryAfter': error.retryAfter?.inSeconds,
                'leaksKey': secrets.any(
                    (secret) => '$error ${error.message}'.contains(secret)),
              },
              equals({
                ...expectedError,
                'class': className,
                'isA': true,
                'leaksKey': false
              }));
        }

        final planned = (expected['delays'] as List<Object?>?) ?? const [];
        expect([
          for (final (retry, seconds) in delays.indexed)
            retry < planned.length &&
                    planned[retry] == 'backoff' &&
                    seconds >= 0.25 * pow(2, retry) &&
                    seconds <= 0.75 * pow(2, retry)
                ? 'backoff'
                : seconds,
        ], equals(planned));

        final requests =
            (await _getJson(http, Uri.parse('$server/_requests/$name'))
                    as List<Object?>)
                .cast<Map<String, Object?>>();
        final headersOf = [
          for (final r in requests) (r['headers'] as Map<String, Object?>)
        ];
        if (expected['attempts'] != null) {
          expect(requests, hasLength(expected['attempts']));
        }
        final request = expected['request'] as Map<String, Object?>?;
        if (request != null && request.containsKey('authorization')) {
          expect(headersOf.firstOrNull?['authorization'],
              equals(request['authorization']));
        }
        if (expected['keyFetches'] != null) {
          expect(keyFetches, expected['keyFetches']);
        }
        if (expected['authorizations'] != null) {
          expect([for (final headers in headersOf) headers['authorization']],
              equals(expected['authorizations']));
        }
        final proofs = [for (final r in requests) r['deviceProof']];
        final deviceProofs = expected['deviceProofs'] as int?;
        if (deviceProofs == null) {
          expect([for (final headers in headersOf) headers['dpop']],
              everyElement(isNull));
        } else {
          expect(
              proofs,
              equals([
                for (var i = 0; i < deviceProofs; i++)
                  {
                    'valid': true,
                    'problem': null,
                    'thumbprint': deviceKey!.thumbprint,
                    'jti': isA<String>(),
                  }
              ]));
          expect({
            for (final proof in proofs) (proof as Map<String, Object?>)['jti']
          }, hasLength(deviceProofs));
        }
        if (entry['method'] == 'getResult' ||
            entry['method'] == 'waitForResult') {
          // A GET for the id as one segment of the path, with the key, and nothing in a body.
          expect(
              [
                for (final (index, recorded) in requests.indexed)
                  {
                    'method': recorded['method'],
                    'path': recorded['path'],
                    'body': recorded['body'],
                    'userAgent':
                        userAgent.hasMatch('${headersOf[index]['user-agent']}'),
                  }
              ],
              equals([
                for (final _ in requests)
                  {
                    'method': 'GET',
                    'path': request?['path'] ?? '/v1/results/$resultId',
                    'body': '',
                    'userAgent': true,
                  }
              ]));
          return;
        }
        final sent = [
          for (final recorded in requests)
            jsonDecode(recorded['body'] as String) as Map<String, Object?>
        ];
        if (entry['method'] == 'createPublishableKey') {
          for (final (index, recorded) in requests.indexed) {
            final headers = headersOf[index];
            expect(
                {
                  'method': recorded['method'],
                  'path': recorded['path'],
                  'json': RegExp('^application/json')
                      .hasMatch('${headers['content-type']}'),
                  'userAgent': userAgent.hasMatch('${headers['user-agent']}'),
                  'body': sent[index],
                },
                equals({
                  'method': 'POST',
                  'path': '/v1/publishable-keys',
                  'json': true,
                  'userAgent': true,
                  'body': request?['body'] ?? const <String, Object?>{},
                }));
          }
          return;
        }
        final submitting =
            entry['method'] == 'submit' || entry['method'] == 'submitLarge';
        if (request != null && request.containsKey('body') && sent.isNotEmpty) {
          expect(sent.first, equals(request['body']));
        }
        // With segments listed, each request carries one of them, checked below; otherwise
        // every request carries the case's text.
        final segments = (expected['segments'] as List<Object?>?)?.cast<int>();
        expect([for (final body in sent) body['model']],
            equals(expected['models'] ?? [for (final _ in sent) model]));
        for (final (index, recorded) in requests.indexed) {
          final headers = headersOf[index];
          expect(
              {
                'method': recorded['method'],
                'path': recorded['path'],
                'json': RegExp('^application/json')
                    .hasMatch('${headers['content-type']}'),
                'userAgent': userAgent.hasMatch('${headers['user-agent']}'),
                'body': sent[index],
              },
              equals({
                'method': 'POST',
                'path': '/v1/analyze',
                'json': true,
                'userAgent': true,
                'body': {
                  'text': segments == null ? text : sent[index]['text'],
                  if (model != null) 'model': model,
                  // An environment is sent by submit, the one the call named, and by
                  // nothing else.
                  if (submitting) 'environment': environment,
                },
              }));
        }
        if (segments != null) {
          final texts = [for (final body in sent) body['text'] as String];
          expect(
              [for (final segment in texts) segment.length], equals(segments));
          expect(text.startsWith(texts.join()), isTrue);
        }
      });
    }
  });
}

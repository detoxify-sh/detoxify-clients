// What conformance/webhooks.json says every client must do with no request: a result's id,
// and checking a delivery. This client is checked against every vector in it.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:detoxify_sh/src/sha256.dart';
import 'package:test/test.dart';

final _spec = jsonDecode(
    File.fromUri(Directory.current.uri.resolve('../conformance/webhooks.json'))
        .readAsStringSync(encoding: utf8)) as Map<String, Object?>;

List<Map<String, Object?>> _list(String name) =>
    (_spec[name]! as List<Object?>).cast<Map<String, Object?>>();

DateTime _at(Object? seconds) =>
    DateTime.fromMillisecondsSinceEpoch((seconds! as int) * 1000, isUtc: true);

String _hex(List<int> bytes) =>
    [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();

/// An event as the vectors write one: `resultId`, and `result` and `error` only when there.
Map<String, Object?> _event(WebhookEvent event) => {
      'id': event.id,
      'type': event.type,
      'created': event.created,
      'environment': event.environment,
      'resultId': event.resultId,
      if (event.result != null) 'result': event.result!.toJson(),
      if (event.error != null) 'error': event.error!.toJson(),
    };

void main() {
  final verifications = _list('verifications');
  final first = verifications.first;
  final firstHeaders =
      (first['headers']! as Map<String, Object?>).cast<String, String>();

  group('resultId', () {
    for (final vector in _list('resultIds')) {
      test(vector['name'], () {
        expect(
            resultId(vector['text']! as String,
                model: vector['model'] as String?),
            vector['id']);
      });
    }

    test('carries the list of whitespace the vectors do', () {
      final whitespace = (_spec['whitespace']! as List<Object?>).cast<int>();

      expect(whitespace, hasLength(25));
      for (final codePoint in whitespace) {
        final character = String.fromCharCode(codePoint);
        expect(resultId('${character}a$character${character}b$character'),
            resultId('a b'),
            reason: 'U+${codePoint.toRadixString(16)}');
      }
    });
  });

  group('hmacSha256', () {
    // RFC 4231's test cases 1, 2 and 6: a short key, a shorter one, and one longer than a
    // block, which is hashed first.
    test('is RFC 4231\'s', () {
      expect(_hex(hmacSha256(List.filled(20, 0x0b), utf8.encode('Hi There'))),
          'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7');
      expect(
          _hex(hmacSha256(utf8.encode('Jefe'),
              utf8.encode('what do ya want for nothing?'))),
          '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843');
      expect(
          _hex(hmacSha256(
              List.filled(131, 0xaa),
              utf8.encode(
                  'Test Using Larger Than Block-Size Key - Hash Key First'))),
          '60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54');
    });

    for (final (index, vector) in _list('signatures').indexed) {
      test('signs signature $index of the vectors', () {
        expect(
            'v1=${_hex(hmacSha256(
              utf8.encode(vector['secret']! as String),
              utf8.encode(
                  '${vector['id']}.${vector['timestamp']}.${vector['body']}'),
            ))}',
            vector['signature']);
      });
    }
  });

  group('verifyWebhook', () {
    for (final vector in verifications) {
      test(vector['name'], () {
        final secret = vector['secret']! as String;
        final tolerance = vector['toleranceSeconds'] as int?;
        WebhookEvent verify() => verifyWebhook(
              secret,
              (vector['headers']! as Map<String, Object?>)
                  .cast<String, String>(),
              vector['body']! as String,
              tolerance: tolerance == null
                  ? defaultWebhookTolerance
                  : Duration(seconds: tolerance),
              now: _at(vector['now']),
            );

        if (vector['valid'] == true) {
          expect(_event(verify()), vector['event']);
          return;
        }
        expect(
            verify,
            throwsA(isA<DetoxifyException>()
                .having((e) => e.runtimeType, 'class', DetoxifyException)
                .having((e) => e.code, 'code', 'invalid_webhook')
                .having((e) => e.status, 'status', isNull)
                // Nothing an attacker could use, or a log should not hold.
                .having((e) => '$e ${e.message}', 'message',
                    isNot(contains(secret)))));
      });
    }

    for (final (index, vector) in _list('signatures').indexed) {
      test('accepts signature $index of the vectors', () {
        String outcome;
        try {
          verifyWebhook(
            vector['secret']! as String,
            {
              'webhook-id': vector['id']! as String,
              'webhook-timestamp': '${vector['timestamp']}',
              'webhook-signature': vector['signature']! as String,
            },
            vector['body']! as String,
            now: _at(vector['timestamp']),
          );
          outcome = 'genuine';
        } on DetoxifyException catch (error) {
          outcome = error.message;
        }
        // Genuine: whether it is also an event is the body's affair.
        expect(outcome, matches(RegExp(r'^genuine$|is not an event')));
      });
    }

    test(
        'takes the body as bytes, as a server that has not decoded it holds it',
        () {
      final bytes = utf8.encode(first['body']! as String);
      final now = _at(first['now']);

      for (final body in <Object>[
        bytes,
        Uint8List.fromList(bytes),
        [...bytes]
      ]) {
        expect(
            _event(verifyWebhook(first['secret']! as String, firstHeaders, body,
                now: now)),
            first['event']);
      }
      // Bytes that are not the ones signed are not genuine, even when they decode alike.
      expect(
          () => verifyWebhook(
              first['secret']! as String, firstHeaders, [...bytes, 0x20],
              now: now),
          throwsA(isA<DetoxifyException>()
              .having((e) => e.code, 'code', 'invalid_webhook')));
    });

    test('takes nothing else as the body', () {
      expect(
          () => verifyWebhook(
              first['secret']! as String, firstHeaders, const {'id': 'x'},
              now: _at(first['now'])),
          throwsArgumentError);
    });

    test('uses the clock when not told the time, so an old delivery is refused',
        () {
      expect(
          () => verifyWebhook(first['secret']! as String, firstHeaders,
              first['body']! as String),
          throwsA(isA<DetoxifyException>()
              .having((e) => e.code, 'code', 'invalid_webhook')
              .having((e) => e.message, 'message', contains('timestamp'))));
    });

    test('accepts a delivery signed now, by the clock', () {
      const secret = 'whsec_example';
      final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      const body = '{"id":"dlv_1","type":"analysis.completed",'
          '"created":"2027-01-01T12:00:00.000Z","environment":"production",'
          '"result_id":"abc","result":{"model":"granite","scores":{"toxicity":1}}}';
      final signature = _hex(hmacSha256(
          utf8.encode(secret), utf8.encode('dlv_1.$timestamp.$body')));

      final event = verifyWebhook(
          secret,
          {
            'Webhook-Id': 'dlv_1',
            'Webhook-Timestamp': '$timestamp',
            'Webhook-Signature': 'v1=$signature',
          },
          body);

      expect(
          event,
          const WebhookEvent(
            id: 'dlv_1',
            type: 'analysis.completed',
            created: '2027-01-01T12:00:00.000Z',
            environment: 'production',
            resultId: 'abc',
            result:
                AnalyzeResult(model: 'granite', scores: Scores(toxicity: 1)),
          ));
      expect(event.toJson(), jsonDecode(body));
    });

    test('refuses to check anything without a secret', () {
      expect(
          () => verifyWebhook('', firstHeaders, first['body']! as String),
          throwsA(isA<DetoxifyException>()
              .having((e) => e.code, 'code', 'invalid_configuration')));
    });

    test('says which check failed, and never what the signature should be', () {
      final expected = firstHeaders['webhook-signature']!;
      String refusal(Map<String, String> headers) {
        try {
          verifyWebhook(
              first['secret']! as String, headers, first['body']! as String,
              now: _at(first['now']));
        } on DetoxifyException catch (error) {
          return '$error';
        }
        return 'accepted';
      }

      final wrong = refusal({...firstHeaders, 'webhook-signature': 'v1=00'});
      expect(wrong, contains('signature does not match'));
      expect(wrong, isNot(contains(expected.substring(3))));
      expect(refusal({...firstHeaders}..remove('webhook-id')),
          contains('header is missing'));
      expect(refusal({...firstHeaders, 'webhook-timestamp': '9' * 40}),
          contains('timestamp is too far from now'));
    });
  });
}

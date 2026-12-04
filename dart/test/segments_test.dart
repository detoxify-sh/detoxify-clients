import 'dart:convert';
import 'dart:io';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:detoxify_sh/src/segments.dart';
import 'package:test/test.dart';

Map<String, double> _scores(double toxicity, double insult) => {
      'toxicity': toxicity,
      'severe_toxicity': 0.1,
      'obscene': 0.1,
      'threat': 0.1,
      'insult': insult,
      'identity_attack': 0.1,
    };

Map<String, Object> _result(double toxicity, double insult) =>
    {'model': 'original', 'scores': _scores(toxicity, insult)};

/// A client of a real server on a free port that answers each request with the next scores (the
/// last repeating), and the texts that server was sent.
Future<(Detoxify, List<String>)> _clientWith(
  List<Map<String, double>> answers, {
  bool splitLongTexts = true,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final sent = <String>[];
  server.listen((request) async {
    final body = jsonDecode(await utf8.decoder.bind(request).join())
        as Map<String, Object?>;
    sent.add(body['text'] as String);
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode({
      'model': 'original',
      'scores': answers[
          sent.length > answers.length ? answers.length - 1 : sent.length - 1],
    }));
    await request.response.close();
  });
  addTearDown(() => server.close(force: true));
  final client = Detoxify(
    baseUrl: 'http://127.0.0.1:${server.port}',
    environment: const {},
    splitLongTexts: splitLongTexts,
  );
  addTearDown(() => client.close(force: true));
  return (client, sent);
}

void main() {
  group('segmentsOf', () {
    test('leaves a text that fits alone, whatever is in it', () {
      for (final text in ['', 'hi', '   ', 'a' * maxTextLength]) {
        expect(segmentsOf(text), [text]);
      }
    });

    test(
        'cuts after the last sentence that fits, then after the last word, then at the limit',
        () {
      expect(segmentsOf('One two. Three four! Five six? Seven', 12),
          ['One two.', ' Three four!', ' Five six?', ' Seven']);
      expect(segmentsOf('alpha beta gamma delta', 12),
          ['alpha beta ', 'gamma delta']);
      expect(segmentsOf('abcdefghij', 4), ['abcd', 'efgh', 'ij']);
    });

    test(
        "does not take a full stop inside a word or number for a sentence's end",
        () {
      expect(segmentsOf('v1.2.3 costs 4.50 today ok', 16),
          ['v1.2.3 costs ', '4.50 today ok']);
    });

    test('never parts the two halves of one character', () {
      expect(segmentsOf('a${'😀' * 5}', 4), ['a😀', '😀😀', '😀😀']);
    });

    test(
        'leaves out segments that are only whitespace, and sends an all-blank text whole',
        () {
      expect(segmentsOf('word ${' ' * 10}', 5), ['word ']);
      expect(segmentsOf(' \n\t ' * 4, 5), [' \n\t ' * 4]);
    });

    test('loses nothing but blank segments', () {
      final text = 'The quick brown fox. Jumps over! The lazy dog? ' * 2000;

      expect(segmentsOf(text).join(), text);
      expect(
          segmentsOf(text).every((segment) => segment.length <= maxTextLength),
          isTrue);
    });
  });

  group('a long text', () {
    final long = '${'First part. ' * 1500}${'Second part. ' * 1000}';

    test("is sent in segments, and analyze returns each score's highest",
        () async {
      final (client, sent) =
          await _clientWith([_scores(0.9, 0.2), _scores(0.3, 0.7)]);
      final result = await client.analyze(long);

      expect(sent, hasLength(2));
      expect(sent.join(), long);
      expect(result.toJson(), _result(0.9, 0.7));
    });

    test(
        'gives analyzeSegments one result per segment, and a list of one for a short text',
        () async {
      final (client, _) =
          await _clientWith([_scores(0.9, 0.2), _scores(0.3, 0.7)]);

      expect(
          (await client.analyzeSegments(long)).map((result) => result.toJson()),
          [_result(0.9, 0.2), _result(0.3, 0.7)]);
      expect(await client.analyzeSegments('short'), hasLength(1));
    });

    test(
        'caches each segment, so a repeat sends nothing and gives the same results',
        () async {
      final (client, sent) =
          await _clientWith([_scores(0.9, 0.2), _scores(0.3, 0.7)]);
      final first = await client.analyze(long);
      final segments = await client.analyzeSegments(long);

      // Results cannot be changed, so the highest scores are a new result and each segment's
      // is still its own.
      expect(await client.analyze(long), first);
      expect(segments.first.scores.toJson(), _scores(0.9, 0.2));
      // The list is the caller's: changing it does not change the next one.
      segments.clear();
      expect(await client.analyzeSegments(long), hasLength(2));
      expect(sent, hasLength(2));
    });

    test('is sent whole with splitLongTexts off', () async {
      final (client, sent) =
          await _clientWith([_scores(0.1, 0.1)], splitLongTexts: false);

      expect(await client.analyzeSegments(long), hasLength(1));
      expect(sent, [long]);
    });
  });
}

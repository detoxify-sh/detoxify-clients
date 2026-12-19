// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the exception's class and
// code. DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
// With DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs
// a paid plan) and the result waited for, in place of a call that waits.
import 'dart:convert';
import 'dart:io';

import 'package:detoxify_sh/detoxify_sh.dart';

Future<void> main() async {
  final baseUrl = Platform.environment['DETOXIFY_BASE_URL'];
  final detoxify = Detoxify(
    baseUrl: baseUrl == null || baseUrl.isEmpty ? defaultBaseUrl : baseUrl,
  );

  final text = Platform.environment['DETOXIFY_TEXT'] ?? 'hello';
  final environment = Platform.environment['DETOXIFY_EXAMPLE_ENVIRONMENT'];

  try {
    if (environment != null && environment.isNotEmpty) {
      final submission = await detoxify.submit(text, environment: environment);
      final id = submission.id;

      print(jsonEncode(switch (await detoxify.waitForResult(id)) {
        CompletedResult(:final result) => {
            'ok': true,
            'id': id,
            ...result.toJson()
          },
        FailedResult(:final code) => {
            'ok': false,
            'id': id,
            'class': 'DetoxifyException',
            'code': code,
            'status': null,
          },
        // waitForResult never returns one: it throws wait_timeout first.
        PendingResult() => throw StateError('still pending'),
      }));
    } else {
      final result = await detoxify.analyze(text);
      print(jsonEncode({'ok': true, ...result.toJson()}));
    }
  } on DetoxifyException catch (error) {
    print(jsonEncode({
      'ok': false,
      'class': error.runtimeType.toString(),
      'code': error.code,
      'status': error.status,
    }));
  } finally {
    // Without this the process waits for the idle connection to time out before exiting.
    detoxify.close();
  }
}

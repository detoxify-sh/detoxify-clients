// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the exception's class and
// code. DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
import 'dart:convert';
import 'dart:io';

import 'package:detoxify_sh/detoxify_sh.dart';

Future<void> main() async {
  final baseUrl = Platform.environment['DETOXIFY_BASE_URL'];
  final detoxify = Detoxify(
    baseUrl: baseUrl == null || baseUrl.isEmpty ? defaultBaseUrl : baseUrl,
  );

  try {
    final result = await detoxify
        .analyze(Platform.environment['DETOXIFY_TEXT'] ?? 'hello');
    print(jsonEncode({'ok': true, ...result.toJson()}));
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

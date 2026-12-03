# Example

```dart
import 'package:detoxify_sh/detoxify_sh.dart';

Future<void> main() async {
  final detoxify = Detoxify(); // reads DETOXIFY_API_KEY

  try {
    final result = await detoxify.analyze('You are a wonderful person');

    if (result.scores.toxicity > 0.8) {
      // hold the comment for review
    }
  } on QuotaExceededException catch (error) {
    print('More at ${error.helpUrl}');
  } finally {
    detoxify.close();
  }
}
```

[`analyze.dart`](analyze.dart) is the same call as a script that prints one line of JSON.

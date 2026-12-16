# detoxify_sh

The Dart client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from
one call. It is for server-side Dart (Dart Frog, Shelf, command-line tools) on Dart 3.5 and
later, and has no dependencies. It uses `dart:io`, so it does not run in a browser or on the web
platform, and it is not meant for Flutter apps: a key shipped in an app is anyone's key.

```sh
dart pub add detoxify_sh
```

or in `pubspec.yaml`:

```yaml
dependencies:
  detoxify_sh: ^1.0.3
```

```dart
import 'package:detoxify_sh/detoxify_sh.dart';

final detoxify = Detoxify(); // reads DETOXIFY_API_KEY

Future<void> main() async {
  final result = await detoxify.analyze('You are a wonderful person');

  if (result.scores.toxicity > 0.8) {
    // hold the comment for review
  }
  detoxify.close();
}
```

`scores` has six probabilities from 0 to 1: `toxicity`, `severeToxicity`, `obscene`, `threat`,
`insult` and `identityAttack`. Your application chooses the thresholds. `result.toJson()` gives
them under the API's own names (`severe_toxicity`, `identity_attack`).

## In a server

Make one client when the server starts and share it: it keeps connections open and holds the
cache. With Shelf:

```dart
import 'dart:convert';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;

Future<void> main() async {
  final detoxify = Detoxify();

  Future<Response> comment(Request request) async {
    final text = await request.readAsString();
    final result = await detoxify.analyze(text);
    return Response.ok(jsonEncode({'held': result.scores.toxicity > 0.8}));
  }

  await io.serve(comment, 'localhost', 8080);
}
```

With Dart Frog, provide it from middleware, so every route reads the same one:

```dart
// routes/_middleware.dart
import 'package:dart_frog/dart_frog.dart';
import 'package:detoxify_sh/detoxify_sh.dart';

final _detoxify = Detoxify();

Handler middleware(Handler handler) =>
    handler.use(provider<Detoxify>((_) => _detoxify));
```

```dart
// routes/comments.dart
import 'package:dart_frog/dart_frog.dart';
import 'package:detoxify_sh/detoxify_sh.dart';

Future<Response> onRequest(RequestContext context) async {
  final result = await context.read<Detoxify>().analyze(await context.request.body());
  return Response.json(body: {'held': result.scores.toxicity > 0.8});
}
```

## Configuration

```dart
Detoxify(
  apiKey: 'dtx_…', // default: the DETOXIFY_API_KEY environment variable
  useEnvironmentKey: true, // false: with no apiKey, call without a key even if the variable is set
  baseUrl: 'https://api.detoxify.sh', // the default
  timeout: const Duration(seconds: 30), // per attempt
  maxRetries: 2,
  cache: const CacheOptions(maxSize: 1000, maxAge: Duration(hours: 6)), // the default; null turns it off
  splitLongTexts: true, // the default; see Long texts
  httpClient: HttpClient(), // optional: your own, for a proxy, say
);
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server.

Call `close()` when you are done with the client. A command-line program that does not waits a
few seconds for idle connections to time out before it exits.

## Long texts

The API takes up to 20,000 characters in one request (`maxTextLength`, counted as Dart counts a
`String`'s `length`: UTF-16 code units, so an emoji is usually 2). A longer text is sent as
several requests, one after another, each cut after a sentence where one ends in reach,
otherwise after a word.

- `analyze(text)` returns one result: for each score, the highest among the segments. A text is as
  toxic as its worst part.
- `analyzeSegments(text)` returns a list with one result for each segment, in order. It is always a
  list, of one result for a text that fits in one request.

```dart
final results = await detoxify.analyzeSegments(longText);

for (final (index, result) in results.indexed) {
  print('$index ${result.scores.toxicity}');
}
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its exception is thrown and the rest are not sent. With `splitLongTexts: false` a long
text is sent whole and the API refuses it with an `InvalidRequestException`.

## Errors

Everything the client throws is a `DetoxifyException`, with:

- `code`: the API's stable error code;
- `status`: the HTTP status;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `helpUrl`: where to subscribe, pay or sign up;
- `retryAfter`: a `Duration`, if the API said how long to wait.

Catch a subclass to handle one kind of problem:

| Class                         | When                                                                    |
| ----------------------------- | ----------------------------------------------------------------------- |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| `AuthenticationException`     | The API key was not accepted.                                           |
| `QuotaExceededException`      | The free plan's month, or the anonymous day, is used up. See `helpUrl`. |
| `AccountSuspendedException`   | Unpaid usage must be paid first. See `helpUrl`.                         |
| `RateLimitException`          | Too many requests in a short time.                                      |
| `ServiceUnavailableException` | The service could not answer right now.                                 |
| `NetworkException`            | The API could not be reached, or did not answer in time.                |

```dart
try {
  await detoxify.analyze(text);
} on QuotaExceededException catch (error) {
  print('More at ${error.helpUrl}');
}
```

## Retries

These are retried up to `maxRetries` times:

- rate limits;
- a busy or briefly unavailable service;
- a failed or timed-out analysis;
- network failures.

The client waits as long as the API asks, up to 60 seconds, or else backs off exponentially from
half a second. Quota, suspension, key and validation errors are not retried.

A call the API served, but whose answer was lost on the way back, is charged again when it is
retried.

## Caching

The client remembers recent results in memory, so analyzing the same text again returns at once,
without calling the API or being charged. It keeps up to `maxSize` results (the least recently
used go first), each for `maxAge` after it was fetched, however often it is read. `maxAge: null`
keeps results until they are pushed out. Errors are never kept, and two calls for the same text
made at the same time both reach the API.

The cache belongs to the client, so keep one client and reuse it. It lives in the client's
isolate: each isolate that makes its own client has its own cache. A request's text can be up to
20,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it off
with `cache: null` (or `maxSize: 0`).

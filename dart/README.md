# detoxify_sh

The Dart client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from
one call. It is for Flutter apps, which call the API with a short-lived publishable key, and for
server-side Dart (Dart Frog, Shelf, command-line tools), which holds your API key. It needs Dart
3.5 or later and has no dependencies. It uses `dart:io`, so it runs on phones, desktops and
servers, not on the web platform.

```sh
dart pub add detoxify_sh
```

or in `pubspec.yaml`:

```yaml
dependencies:
  detoxify_sh: ^2.1.2
```

## In an app

Your API key must never be in an app, where anyone can read it. Your server mints a short-lived
**publishable key** with it, and the app calls the API directly with that. What the publishable
key uses counts against your account exactly as your own calls do.

In the app:

```dart
import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:http/http.dart' as http; // or however your app calls your server

final detoxify = Detoxify(
  publishableKeyProvider: () async =>
      (await http.read(Uri.parse('https://app.example.com/detoxify-key'))).trim(),
);

Future<bool> shouldHold(String comment) async {
  final result = await detoxify.analyze(comment);
  return result.scores.toxicity > 0.8;
}
```

`scores` has six probabilities from 0 to 1: `toxicity`, `severeToxicity`, `obscene`, `threat`,
`insult` and `identityAttack`. Your application chooses the thresholds. `result.toJson()` gives
them under the API's own names (`severe_toxicity`, `identity_attack`). Only `toxicity` is
certain to be there: each of the others is `null` when the answer does not have it. Another
model may return only `toxicity`, or a seventh score: see
[Choosing a model](#choosing-a-model).

On your server, in a route only your signed-in users can reach:

```dart
final detoxify = Detoxify(); // reads DETOXIFY_API_KEY

Future<Response> detoxifyKey(Request request) async {
  final minted = await detoxify.createPublishableKey(
    expiresIn: const Duration(minutes: 10), // default an hour, at most a day
    maxUnits: 200, // the most it may use
    label: sessionIdOf(request), // shown beside its usage in the console; no personal data
  );
  return Response.ok(minted.key);
}
```

Given a `publishableKeyProvider`, the client fetches a key when it first needs one and again
when the API says the key has expired, then repeats the request. Calls made together share one
fetch, and whatever the provider throws reaches the caller as it is. Given only a
`publishableKey` string, an expired key is an `AuthenticationException`
(`publishable_key_expired`). Given both, the string is used until it expires.

The client has two modes, and you rarely need to name one. It is in **client mode** in a
Flutter app, which can only be on someone's device, and wherever it is given a
`publishableKey`, a `publishableKeyProvider` or a `deviceKey`. Everywhere else (the Dart VM, a
compiled command-line program) it is in **server mode**. `DetoxifyMode.platformDefault` says
which the platform chose, `detoxify.mode` which a client is in, and `mode:` overrides both:
`mode: DetoxifyMode.server` for the rare Flutter program that is your own tool and holds your
API key.

In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it (a `DetoxifyException`
with code `invalid_configuration`, before anything is sent), and it cannot mint. In server mode
it refuses a publishable key the same way.

What each lock does:

- `expiresIn` always applies. Keep it short and let the client fetch a new key.
- `maxUnits` caps what one key can use.
- `allowedOrigins` (such as `['https://app.example.com']`) is for keys given to web pages:
  browsers say which page is calling and a page cannot change that. An app is not a page and a
  program can claim any origin, so in an app rely on the expiry, `maxUnits` and a device key.
- `deviceKey` locks the key to one device, so a copy of it is useless anywhere else.

### Locking a key to a device

The app holds a P-256 key pair. It sends the public key's thumbprint to your server, which
mints a key locked to it, and the client signs every request with the private key (a `DPoP`
header). Dart itself has no P-256, and this package takes no dependency, so you supply two
things: the public key's coordinates and a function that signs. The client does the rest.

Normally the key lives in the platform's key store (Android Keystore, the Secure Enclave),
reached through a plugin, so that the private key cannot be read out even by your own app. Its
`sign` must be ECDSA with SHA-256 over the bytes it is given, returning r then s (64 bytes, not
DER). With a key held in Dart instead, using
[pointycastle](https://pub.dev/packages/pointycastle):

```dart
import 'dart:math';
import 'dart:typed_data';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:pointycastle/export.dart';

Uint8List bytes32(BigInt value) => Uint8List.fromList(
    [for (var i = 31; i >= 0; i--) ((value >> (8 * i)) & BigInt.from(0xff)).toInt()]);

DeviceKey newDeviceKey() {
  final seed = Random.secure();
  final random = FortunaRandom()
    ..seed(KeyParameter(Uint8List.fromList([for (var i = 0; i < 32; i++) seed.nextInt(256)])));
  final pair = (ECKeyGenerator()
        ..init(ParametersWithRandom(ECKeyGeneratorParameters(ECCurve_secp256r1()), random)))
      .generateKeyPair();
  final public = pair.publicKey as ECPublicKey;
  final private = pair.privateKey as ECPrivateKey;

  return DeviceKey(
    x: bytes32(public.Q!.x!.toBigInteger()!),
    y: bytes32(public.Q!.y!.toBigInteger()!),
    sign: (data) async {
      final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
        ..init(true, PrivateKeyParameter<ECPrivateKey>(private));
      final signature = signer.generateSignature(data) as ECSignature;
      return Uint8List.fromList([...bytes32(signature.r), ...bytes32(signature.s)]);
    },
  );
}
```

```dart
final device = newDeviceKey(); // keep the pair to use the same device key next time

final detoxify = Detoxify(
  deviceKey: device,
  publishableKeyProvider: () async => (await http.read(Uri.parse(
          'https://app.example.com/detoxify-key?device=${device.thumbprint}')))
      .trim(),
);
// on your server: createPublishableKey(deviceKey: thumbprintFromTheRequest)
```

`DeviceKey.fromBase64Url` takes the coordinates as a JWK has them. A request made with the key
from another device, or without a proof, is a `PermissionDeniedException` (`key_not_allowed`).

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

## On a server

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
  mode: DetoxifyMode.server, // or .client. Default: client in a Flutter app, or given a client-mode option
  apiKey: 'dtx_…', // server mode. Default: the DETOXIFY_API_KEY environment variable
  useEnvironmentKey: true, // false: with no apiKey, call without a key even if the variable is set
  publishableKey: 'dtxp_…', // client mode: a publishable key from your server
  publishableKeyProvider: fetchKey, // client mode: a function that fetches one
  deviceKey: device, // client mode: the device key the publishable key is locked to
  model: 'textdetox', // optional: the model for every call; see Choosing a model
  baseUrl: 'https://api.detoxify.sh', // the default
  timeout: const Duration(seconds: 30), // per attempt
  maxRetries: 2,
  cache: const CacheOptions(maxSize: 1000, maxAge: Duration(hours: 6)), // the default; null turns it off
  cacheTimeout: const Duration(milliseconds: 250), // the default; for a store, see A cache of your own
  onCacheError: (error, operation) {}, // optional: told when a store fails
  splitLongTexts: true, // the default; see Long texts
  httpClient: HttpClient(), // optional: your own, for a proxy, say
);
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server. In an app, use a publishable
key instead: see [In an app](#in-an-app).

Call `close()` when you are done with the client. A command-line program that does not waits a
few seconds for idle connections to time out before it exits.

## Choosing a model

The API scores with its default model, `detoxify`, unless a call names another. Name one for
every call the client makes, or for one call, which wins over the client's:

```dart
final detoxify = Detoxify(model: 'textdetox');

final result = await detoxify.analyze('Ты замечательный человек');
final other = await detoxify.analyze('You are a wonderful person', model: 'detoxify');
```

`textdetox` reads many languages and returns only `toxicity`. A score the answer does not have
is `null` (and has no entry in `toJson()`), whatever the model, so read the others as nullable:

```dart
print(result.scores.toxicity); // always there
print(result.scores.insult ?? 'not scored by this model');
```

It needs a paid plan: without one the call throws a `PermissionDeniedException` with the code
`model_not_allowed`. A request to it costs more units than one to the default model, and its
longest text is 1,500 characters (`maxTextLengths`); the client splits a longer one, as in
[Long texts](#long-texts).

`unbiased` is English, like the default, and fairer to text that names an identity (a
religion, a race, a sexuality). It returns the six scores and a seventh,
`scores.sexualExplicit` (`sexual_explicit` in `toJson()`), which no other model has and which
is `null` from them. It needs no paid plan and costs the same units, and takes up to 2,000
characters in one request.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

Results are cached per model.

## Long texts

The API takes up to 12,000 characters in one request (`maxTextLength`, counted as Dart counts a
`String`'s `length`: UTF-16 code units, so an emoji is usually 2), and less for some models
(`maxTextLengths`; see [Choosing a model](#choosing-a-model)). A longer text is sent as
several requests, one after another, each cut after a sentence where one ends in reach,
otherwise after a word.

- `analyze(text)` returns one result: for each score the model has, the highest among the segments. A text is as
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

## Asynchronous calls and webhooks

`analyze` waits for the scores. `submit` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `analyze` costs, once scored.

```dart
final submission = await detoxify.submit(
  'You are a wonderful person',
  environment: 'production',
);
print(submission.id);
```

`environment` is one of your account's environments; `model` can be named too. Nothing is read
from or kept in the cache. `submit` sends the text whole, so one longer than the model takes is
refused by the API. For those, `submitLarge` cuts the text as `analyze` does and returns a list,
one submission for each segment, each with its own id and its own delivery. If a segment is
refused its exception is thrown and the rest are not sent; the ones already taken stay taken.

### Fetching a result

```dart
switch (await detoxify.getResult(id)) {
  case CompletedResult(:final result):
    print(result.scores.toxicity);
  case FailedResult(:final code):
    print(code);
  case PendingResult():
    break; // Not scored yet.
}
```

A result is kept for three days after your last call for it. After that, or for an id that is
not yours, `getResult` throws a `DetoxifyException` whose `code` is `not_found`. Fetching is
free.

With no webhook to receive it (a script, a test), wait for it:

```dart
final result = await detoxify.waitForResult(
  id,
  timeout: const Duration(seconds: 30),
);
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is a `CompletedResult` or a `FailedResult`. If the waits would pass `timeout`
(60 seconds unless you say) it throws a `DetoxifyException` whose `code` is `wait_timeout`; the
result may still come.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_...`, shown once in the console when
you add the webhook). `verifyWebhook` checks the signature and the delivery's age, and returns
what it says. Give it the body exactly as it arrived, before any JSON parsing. With Shelf:

```dart
import 'dart:async';
import 'dart:io';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:shelf/shelf.dart';

final _secret = Platform.environment['DETOXIFY_WEBHOOK_SECRET']!;

Future<Response> detoxifyWebhook(Request request) async {
  final body = await request.readAsString();
  final WebhookEvent event;

  try {
    event = verifyWebhook(_secret, request.headers, body);
  } on DetoxifyException catch (error) {
    if (error.code == 'invalid_webhook') return Response.badRequest();
    rethrow;
  }

  // Answer within 10 seconds; do the work afterwards.
  unawaited(Future(() {
    if (event.type == 'analysis.completed') {
      print('${event.resultId} ${event.result?.scores.toxicity}');
    } else if (event.type == 'analysis.failed') {
      print('${event.resultId} ${event.error?.code}');
    }
  }));
  return Response(204);
}
```

The body can also be its bytes, a `List<int>`, when that is how you hold it. `event.id` is the
same on every retry of a delivery, so drop one you have already handled. `event.resultId` is the
id `submit` answered with. It never carries the text. To find the text without keeping the ids
you were given, compute the id from the text:

```dart
final id = resultId(text); // or resultId(text, model: 'unbiased')
```

`resultId` and `verifyWebhook` are plain functions: they need no client and no key.

## Errors

Everything the client throws is a `DetoxifyException`, with:

- `code`: the API's stable error code (`invalid_configuration` for a client set up in a way it
  refuses, found before anything is sent; `invalid_webhook` and `wait_timeout` are in
  [Asynchronous calls and webhooks](#asynchronous-calls-and-webhooks));
- `status`: the HTTP status, or null if no response arrived;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `helpUrl`: where to subscribe, pay or sign up;
- `retryAfter`: a `Duration`, if the API said how long to wait.

Catch a subclass to handle one kind of problem:

| Class                         | When                                                                                                                                     |
| ----------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                                  |
| `AuthenticationException`     | The key was not accepted, or a publishable key has expired.                                                                              |
| `PermissionDeniedException`   | A publishable key away from its origin or device; a model or an asynchronous call the plan lacks (`model_not_allowed`, `plan_required`). |
| `QuotaExceededException`      | The month, the anonymous day or a publishable key's units are used up.                                                                   |
| `AccountSuspendedException`   | Unpaid usage must be paid first. See `helpUrl`.                                                                                          |
| `RateLimitException`          | Too many requests in a short time.                                                                                                       |
| `ServiceUnavailableException` | The service could not answer right now.                                                                                                  |
| `NetworkException`            | The API could not be reached, or did not answer in time.                                                                                 |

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
12,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it off
with `cache: null` (or `maxSize: 0`).

### A cache of your own: Redis, a database, the device's storage

Memory is per isolate, and gone when the program ends. To keep results somewhere else, give
`cache` a store: any class with these two methods. The client then keeps results there, in place
of memory.

```dart
abstract interface class CacheStore {
  FutureOr<String?> get(String key); // the string kept under the key, or null
  FutureOr<void> set(String key, String value, int ttlSeconds);
}
```

This package comes with no store and depends on no driver. You write the few lines that fit what
you have. On a server, Redis shares results between every process. Here with the
[`redis`](https://pub.dev/packages/redis) package; any other client that can send `GET` and
`SET` with `EX` does as well, to Redis, Valkey, KeyDB or Dragonfly:

```dart
import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:redis/redis.dart';

class RedisStore implements CacheStore {
  RedisStore(this.redis);

  final Command redis;

  @override
  Future<String?> get(String key) async =>
      await redis.send_object(['GET', key]) as String?;

  @override
  Future<void> set(String key, String value, int ttlSeconds) =>
      redis.send_object(['SET', key, value, 'EX', ttlSeconds]);
}

final redis = await RedisConnection().connect('localhost', 6379);
final detoxify = Detoxify(cache: RedisStore(redis));
```

In an app, files keep results from one launch to the next. In Flutter, give it the directory
from `getApplicationCacheDirectory()` (the `path_provider` package):

```dart
import 'dart:io';

import 'package:detoxify_sh/detoxify_sh.dart';

class FileStore implements CacheStore {
  FileStore(this.directory);

  final Directory directory;

  File _file(String key) =>
      File('${directory.path}/${key.replaceAll(':', '_')}');

  @override
  Future<String?> get(String key) async {
    final file = _file(key);
    if (!await file.exists()) return null;
    final content = await file.readAsString();
    final line = content.indexOf('\n');
    final expires = int.parse(content.substring(0, line));
    if (DateTime.now().millisecondsSinceEpoch >= expires) return null;
    return content.substring(line + 1);
  }

  @override
  Future<void> set(String key, String value, int ttlSeconds) async {
    final expires = DateTime.now().millisecondsSinceEpoch + ttlSeconds * 1000;
    await directory.create(recursive: true);
    await _file(key).writeAsString('$expires\n$value');
  }
}

final detoxify = Detoxify(
  cache: FileStore(Directory('${cacheDirectory.path}/detoxify')),
  publishableKeyProvider: fetchKeyFromYourServer,
);
```

Both are examples to start from, not part of the package. The file store never deletes a file
whose time has passed; it only stops reading it. The system clears an app's cache directory when
it needs the space.

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model's name and the text. A call that names no model has the key of one that names
  `detoxify`. The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store. Other clients, such as the one for Node.js, come with stores for Redis,
  PostgreSQL, MariaDB, MySQL and SQLite. To share a table with them from Dart, send the same
  statements from your own store.
- **A result is kept six hours** from when it was fetched: that is the `ttlSeconds` your store
  is given. A store may keep it for less.

A store never fails a call. If a read fails, or takes longer than `cacheTimeout` (default 250
milliseconds), the client calls the API; if a write does, the result is not kept. A store that
is still working when the limit passes is left to finish, and its answer is ignored. Pass
`onCacheError` to hear of it:

```dart
final detoxify = Detoxify(
  cache: RedisStore(redis),
  cacheTimeout: const Duration(milliseconds: 100),
  onCacheError: (error, operation) =>
      stderr.writeln('detoxify cache ${operation.name}: $error'),
);
```

`operation` is `CacheOperation.get` or `CacheOperation.set`. A store that was too slow is
reported as a `TimeoutException`.

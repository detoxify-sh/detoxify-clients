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
  detoxify_sh: ^1.1.0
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
them under the API's own names (`severe_toxicity`, `identity_attack`).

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
  baseUrl: 'https://api.detoxify.sh', // the default
  timeout: const Duration(seconds: 30), // per attempt
  maxRetries: 2,
  cache: const CacheOptions(maxSize: 1000, maxAge: Duration(hours: 6)), // the default; null turns it off
  splitLongTexts: true, // the default; see Long texts
  httpClient: HttpClient(), // optional: your own, for a proxy, say
);
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server. In an app, use a publishable
key instead: see [In an app](#in-an-app).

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

- `code`: the API's stable error code (`invalid_configuration` for a client set up in a way it
  refuses, found before anything is sent);
- `status`: the HTTP status, or null if no response arrived;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `helpUrl`: where to subscribe, pay or sign up;
- `retryAfter`: a `Duration`, if the API said how long to wait.

Catch a subclass to handle one kind of problem:

| Class                         | When                                                                    |
| ----------------------------- | ----------------------------------------------------------------------- |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| `AuthenticationException`     | The key was not accepted, or a publishable key has expired.             |
| `PermissionDeniedException`   | A publishable key used from an origin or device it is not locked to.    |
| `QuotaExceededException`      | The month, the anonymous day or a publishable key's units are used up.  |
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

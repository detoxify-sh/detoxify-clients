# DetoxifySh

The Swift client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from
one call. For apps on iOS 16, macOS 13, tvOS 16 and watchOS 9 or later, and for server-side Swift
(Vapor, Hummingbird) on macOS and Linux. It is Swift 6 code that uses `URLSession` and
async/await, and has no dependencies.

Add it to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/detoxify-sh/detoxify-clients", from: "2.1.2"),
],
targets: [
    .target(name: "App", dependencies: [
        .product(name: "DetoxifySh", package: "detoxify-clients"),
    ]),
]
```

## In an app

Your API key must never be in an app, where anyone who has the app can read it. Your server mints
a short-lived **publishable key** with it, and the app calls the API directly with that. What the
publishable key uses counts against your account exactly as your own calls do.

In the app, tell the client how to fetch a key from your server:

```swift
import DetoxifySh

let detoxify = DetoxifyClient(
    publishableKey: {
        // A route of your own, which only your signed-in users can reach.
        let url = URL(string: "https://app.example.com/detoxify-key")!
        let (data, _) = try await URLSession.shared.data(from: url)
        return String(decoding: data, as: UTF8.self)
    })

let result = try await detoxify.analyze(comment)

if result.scores.toxicity > 0.8 {
    // ask them to think again
}
```

`result.scores` has six probabilities from 0 to 1: `toxicity`, `severeToxicity`, `obscene`,
`threat`, `insult` and `identityAttack`. Your application chooses the thresholds. (Only
`toxicity` is certain to be there: each of the others is `nil` when the answer does not have
it, as with another [model](#models) that returns only `toxicity`.)

Given a function, the client fetches a key when it first needs one and again when the API says the
key has expired, then repeats the request. Calls made together share one fetch, and what the
function throws is thrown by `analyze` unchanged. Given a string
(`publishableKey: "dtxp_…"`), an expired key is an `.authentication` error
(`publishable_key_expired`). Keep one client for the life of the app, so it keeps its key and its
cache.

A client given a publishable key is in **client mode**, on every platform. Given no key, it is in
client mode on iOS, tvOS, watchOS and visionOS, where the code can only be in an app on someone's
device, and in **server mode** on macOS and Linux (`Mode.platformDefault`). Naming a mode
(`mode: .server`, `mode: .client`) always wins; a Mac app that calls without a key names
`mode: .client`.

On your server, any of the clients mints the key. In Swift (server mode, which is what
`DetoxifyClient()` is on macOS and Linux):

```swift
let detoxify = DetoxifyClient() // reads DETOXIFY_API_KEY

// In a route only your signed-in users can reach:
let publishable = try await detoxify.createPublishableKey(
    expiresIn: .seconds(600), // default an hour, at most 24 hours
    allowedOrigins: ["https://app.example.com"], // for keys used from web pages
    maxUnits: 200, // the most it may use
    label: session.id // shown beside its usage in the console; no personal data
)

return publishable.key
```

In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it, and it cannot mint. So on
iOS, tvOS, watchOS and visionOS `DetoxifyClient(apiKey: "dtx_…")` is refused. In
server mode it refuses a publishable key the same way. Making a client never throws, so a client
set up in a way it refuses throws from every call instead, before anything is sent: a
`DetoxifyError` with code `invalid_configuration`.

What each lock does:

- `expiresIn` always applies. Keep it short and let the client fetch a new key.
- `maxUnits` caps what one key can use.
- `allowedOrigins` stops other websites using a key meant for your web pages: browsers say which
  page is calling and a page cannot change that. An app sends no origin, so do not set it on a
  key for an app.
- `deviceKey` locks the key to one device, so a copy of it is useless anywhere else.

### Device keys

A device key is a P-256 key pair the device makes. The app sends its server the key's
`thumbprint`, the server mints a publishable key locked to it, and the client then signs every
request with the private key (a `DPoP` header). Give the client a function that takes the device
key, and it makes the key and does the signing itself:

```swift
import DetoxifySh

let detoxify = DetoxifyClient(
    publishableKey: { device in
        // Your server calls createPublishableKey(deviceKey: thumbprintFromTheRequest).
        var url = URLComponents(string: "https://app.example.com/detoxify-key")!
        url.queryItems = [URLQueryItem(name: "device", value: device.thumbprint)]
        let (data, _) = try await URLSession.shared.data(from: url.url!)
        return String(decoding: data, as: UTF8.self)
    })
```

The function is given the same device key every time it is called. That key is held in memory, so
the app has a new one each time it starts, and asks your server for a publishable key locked to
it. To keep one device key for good, make it in the Secure Enclave and give it to the client,
which then passes that one to your function:

```swift
import CryptoKit
import DetoxifySh

let detoxify = DetoxifyClient(
    publishableKey: { device in try await myServer.detoxifyKey(device: device.thumbprint) },
    deviceKey: DeviceKey(try SecureEnclave.P256.Signing.PrivateKey()))
```

A private key made in the Secure Enclave cannot be read out, even by your own app. To use the same
device key the next time the app starts, store the private key's `dataRepresentation` in the
keychain and load it with `SecureEnclave.P256.Signing.PrivateKey(dataRepresentation:)`. Other ways
to make a `DeviceKey`:

- `DeviceKey()` makes a key held in memory, new each time the app starts (and the only kind the
  simulator can make, having no Secure Enclave). It is what the client makes when you give none.
- `DeviceKey(privateKey)` takes a CryptoKit `P256.Signing.PrivateKey` you made or loaded.
- `try DeviceKey(publicKey: data) { message in … }` is for a key held elsewhere, such as a `SecKey`
  in the keychain: the public key as 64 bytes (x then y) or 65 (starting with 4), and a function
  that signs a message with ES256 and returns the signature as 64 bytes or DER. This is the only
  form on Linux, which has no CryptoKit; there the client cannot make a device key, so give this
  one as `deviceKey` beside a function that takes no parameter.

With a `deviceKey` and a string or a function that takes no parameter, the client signs every
request with that key all the same. With neither a `deviceKey` nor a function that takes one, it
signs nothing.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of them
within five minutes. The console's Usage page lists each publishable key, what it used and how
often it was refused.

## On your server

```swift
import DetoxifySh

let detoxify = DetoxifyClient() // reads DETOXIFY_API_KEY
let result = try await detoxify.analyze("You are a wonderful person")

if result.scores.toxicity > 0.8 {
    // hold the comment for review
}
```

`AnalyzeResult` and `Scores` are `Codable`, with the API's names (`severe_toxicity`,
`identity_attack`).

### Vapor

Make one client when the app starts and keep it; it is `Sendable`, so every request can use it:

```swift
import DetoxifySh
import Vapor

struct Comment: Content { var text: String }

func routes(_ app: Application) throws {
    let detoxify = DetoxifyClient(apiKey: Environment.get("DETOXIFY_API_KEY"))

    app.post("comments") { request async throws -> HTTPStatus in
        let comment = try request.content.decode(Comment.self)
        let result = try await detoxify.analyze(comment.text)
        return result.scores.toxicity > 0.8 ? .accepted : .ok
    }
}
```

Hummingbird is the same: make the client once and call `analyze` from your handlers.

## Configuration

```swift
DetoxifyClient(
    apiKey: "dtx_…", // left out: DETOXIFY_API_KEY, in server mode; nil calls without a key
    model: "textdetox", // left out: the API's default model; see Models
    baseURL: URL(string: "https://api.detoxify.sh")!, // the default
    timeout: .seconds(30), // per attempt
    maxRetries: 2,
    cache: CacheOptions(maxSize: 1000, maxAge: .seconds(6 * 60 * 60)), // the default; nil turns it off
    // or cache: a store of your own, with cacheTimeout: and onCacheError:; see Caching
    splitLongTexts: true, // the default; see Long texts
    session: .shared // the URLSession to send with
)
```

In an app, the first arguments are these instead (the rest are the same):

```swift
DetoxifyClient(
    publishableKey: "dtxp_…", // or a function that fetches one, with or without the device key
    deviceKey: device // signs each request; see Device keys
)
```

Every form also takes `mode:` first. Its default is `.client` with a publishable key and otherwise
the platform's: `.client` on iOS, tvOS, watchOS and visionOS, `.server` on macOS and Linux.

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. In server mode, leaving `apiKey` out reads
`DETOXIFY_API_KEY`; passing `nil` sends no key whatever the environment holds. Keep the key on your server. In an app you ship to
people's devices, use a publishable key instead: see [In an app](#in-an-app).

Cancelling the task that calls `analyze` cancels the call, including any wait before a retry; it
then throws `CancellationError`.

## Models

The API has more than one model. Left to itself the client names none and the API uses its
default, `detoxify`, which returns six scores. Name another for every call
the client makes, or for one call, which wins over the client's:

```swift
let detoxify = DetoxifyClient(model: "textdetox")
let result = try await detoxify.analyze("Ты замечательный человек")

// Or for this call only, with any client:
let other = try await detoxify.analyze(comment, model: "detoxify")
```

`textdetox` reads many languages and returns only `toxicity`. In `Scores`, `toxicity` is a
`Double` and the others are optional, `nil` when the answer does not have them, whatever the
model:

```swift
if result.scores.toxicity > 0.8 || (result.scores.insult ?? 0) > 0.8 {
    // hold the comment for review
}
```

- `textdetox` needs a paid plan. Without one the call throws a `.permissionDenied` error with the
  code `model_not_allowed`, and its `helpURL` says where to get a plan.
- It costs more units for the same text than the default model.
- Its longest text is 1,500 characters in one request, not 12,000
  (`DetoxifyClient.maxTextLengths`). The client splits a longer one as it does any
  [long text](#long-texts), and `analyze` returns the highest `toxicity` among the segments.

`unbiased` is English, like the default, and fairer to text that names an identity (a religion, a
race, a sexuality). It returns the six scores and a seventh, `scores.sexualExplicit`, which no
other model has: it is `nil` from any other. It needs no paid plan and costs the same units, and
takes up to 2,000 characters in one request.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

A model's name is sent as you give it, so a model newer than this client works too; its texts are
split at the default model's limit. Results are cached for each model apart.

## Long texts

The API takes up to 12,000 characters in one request (`DetoxifyClient.maxTextLength`; a
[model](#models) you name may take fewer). They are
counted in UTF-16 code units, `text.utf16.count`, not `text.count`: an emoji is one `Character`
and two or more code units. A longer text is sent as several requests, one after another, each
cut after a sentence where one ends in reach, otherwise after a word.

- `analyze(text)` returns one result: for each score, the highest among the segments. A text is as
  toxic as its worst part.
- `analyzeSegments(text)` returns an array with one result for each segment, in order. It is always
  an array, of one result for a text that fits in one request.

```swift
let results = try await detoxify.analyzeSegments(longText)

for (index, result) in results.enumerated() {
    print(index, result.scores.toxicity)
}
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is thrown and the rest are not sent. With `splitLongTexts: false` a long text is
sent whole and the API refuses it with an `.invalidRequest` error.

## Asynchronous calls and webhooks

`analyze` waits for the scores. `submit` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `analyze` costs, once scored.

```swift
let submission = try await detoxify.submit(
    "You are a wonderful person", environment: "production")
print(submission.id)
```

`environment` is one of your account's environments; `model:` can be named too. Nothing is read
from or kept in the cache. `submit` sends the text whole, so one longer than the model takes is
refused by the API. For those, `submitLarge` cuts the text as `analyze` does and returns an array,
one submission for each segment, each with its own id and its own delivery. If a segment is
refused its error is thrown and the rest are not sent; the ones already taken stay taken.

### Fetching a result

```swift
switch try await detoxify.getResult(submission.id) {
case .completed(_, let result): print(result.scores.toxicity)
case .failed(_, let code, _): print(code)
case .pending: break  // Not scored yet.
}
```

A result is kept for three days after your last call for it. After that, or for an id that is
not yours, `getResult` throws a `DetoxifyError` whose `code` is `not_found`. Fetching is free.

With no webhook to receive it (a script, a test), wait for it:

```swift
let result = try await detoxify.waitForResult(submission.id, timeout: .seconds(30))
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is `.completed` or `.failed`. If the waits would pass `timeout` (60 seconds
unless you say) it throws a `DetoxifyError` whose `code` is `wait_timeout`; the result may still
come. Cancelling the task stops the wait.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `DetoxifyClient.verifyWebhook` checks the signature and the delivery's
age, and returns what it says. Give it the body exactly as it arrived, before any JSON parsing,
as `Data` or as a `String`. In Vapor:

```swift
import DetoxifySh
import Vapor

func routes(_ app: Application) throws {
    let secret = Environment.get("DETOXIFY_WEBHOOK_SECRET") ?? ""

    app.on(.POST, "webhooks", "detoxify", body: .collect(maxSize: "1mb")) {
        request async throws -> HTTPStatus in
        let headers = Dictionary(
            request.headers.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        let body = request.body.data.map { Data(buffer: $0) } ?? Data()
        let event: WebhookEvent

        do {
            event = try DetoxifyClient.verifyWebhook(secret: secret, headers: headers, body: body)
        } catch let error as DetoxifyError where error.code == "invalid_webhook" {
            return .badRequest
        }

        // Answer within 10 seconds; do the work afterwards.
        Task {
            if event.type == "analysis.completed", let result = event.result {
                print(event.resultID, result.scores.toxicity)
            } else if event.type == "analysis.failed", let error = event.error {
                print(event.resultID, error.code)
            }
        }
        return .noContent
    }
}
```

`event.id` is the same on every retry of a delivery, so drop one you have already handled.
`event.resultID` is the id `submit` answered with. It never carries the text. To find the text
without keeping the ids you were given, compute the id from the text:

```swift
let id = DetoxifyClient.resultID(for: text)  // or resultID(for: text, model: "unbiased")
```

`resultID` and `verifyWebhook` need no client and no key, and work on every platform, Linux
included.

## Errors

Everything else the client's calls throw is a `DetoxifyError` (apart from what your own key
function or signing function throws), with:

- `kind`: what sort of problem it is (below);
- `code`: the API's stable error code; or `invalid_configuration` for a client set up in a way it
  refuses, `invalid_webhook` from `verifyWebhook`, `wait_timeout` from `waitForResult`;
- `status`: the HTTP status;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `helpURL`: where to subscribe, pay or sign up;
- `retryAfter`: how long to wait, if the API said.

Branch on `kind` to handle one kind of problem:

| Kind                  | When                                                                                                                                 |
| --------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| `.invalidRequest`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                              |
| `.authentication`     | The key was not accepted, or a publishable key has expired.                                                                          |
| `.permissionDenied`   | A publishable key off its origin or device; a model or an asynchronous call not in your plan (`model_not_allowed`, `plan_required`). |
| `.quotaExceeded`      | The month, the anonymous day or a publishable key's units are used up.                                                               |
| `.accountSuspended`   | Unpaid usage must be paid first. See `helpURL`.                                                                                      |
| `.rateLimit`          | Too many requests in a short time.                                                                                                   |
| `.serviceUnavailable` | The service could not answer right now.                                                                                              |
| `.network`            | The API could not be reached, or did not answer in time.                                                                             |
| `.other`              | Anything else, such as a code newer than this client.                                                                                |

```swift
do {
    _ = try await detoxify.analyze(text)
} catch let error as DetoxifyError where error.kind == .quotaExceeded {
    print("More at \(error.helpURL?.absoluteString ?? "the console")")
}
```

## Retries

These are retried up to `maxRetries` times:

- rate limits;
- a busy or briefly unavailable service;
- a failed or timed-out analysis;
- network failures.

The client waits as long as the API asks, up to 60 seconds, or else backs off exponentially from
half a second. Quota, suspension, key and validation errors are not retried. An expired
publishable key is not a retry: with a key function, the client fetches a new key and sends the
request again at once.

A call the API served, but whose answer was lost on the way back, is charged again when it is
retried.

## Caching

The client remembers recent results in memory, so analyzing the same text again returns at once,
without calling the API or being charged. It keeps up to `maxSize` results (the least recently
used go first), each for `maxAge` after it was fetched, however often it is read. A `nil` `maxAge`
keeps results until they are pushed out. Errors are never kept, and two calls for the same text at
the same moment each call the API.

The cache belongs to the client (an actor inside it), so keep one client and share it. A request's
text can be up to 12,000 characters, so at the default size the cache holds a few tens of megabytes
at most. Turn it off with `cache: nil` (or `maxSize: 0`).

### A cache of your own: files, Redis and others

Memory lasts as long as the app runs, and belongs to one process. To keep results longer, or to
share them between servers, give `cache` a store. The client then keeps results there, in place
of memory. A store is two functions:

```swift
public protocol CacheStore: Sendable {
    func get(_ key: String) async throws -> String? // nil when there is none
    func set(_ key: String, value: String, ttlSeconds: Int) async throws
}
```

This package has no store of its own and depends on no driver: you write the few lines that
suit where your code runs.

**In an app**, a file for each result keeps them between runs:

```swift
import DetoxifySh
import Foundation

struct FileCacheStore: CacheStore {
    /// Such as the app's caches folder, which the system empties when space is short.
    let directory: URL

    private struct Entry: Codable {
        var value: String
        var expiresAt: Date
    }

    func get(_ key: String) async throws -> String? {
        guard let data = try? Data(contentsOf: file(key)) else { return nil }
        let entry = try JSONDecoder().decode(Entry.self, from: data)
        return entry.expiresAt > Date() ? entry.value : nil
    }

    func set(_ key: String, value: String, ttlSeconds: Int) async throws {
        let entry = Entry(value: value, expiresAt: Date().addingTimeInterval(Double(ttlSeconds)))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(entry).write(to: file(key), options: .atomic)
    }

    private func file(_ key: String) -> URL {
        // A key is "detoxify:v4:" and a hash; a colon is not welcome in every file name.
        directory.appendingPathComponent(key.replacingOccurrences(of: ":", with: "-"))
    }
}

let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
let detoxify = DetoxifyClient(
    publishableKey: { device in try await myServer.detoxifyKey(device: device.thumbprint) },
    cache: FileCacheStore(directory: caches.appendingPathComponent("detoxify"))
)
```

It never deletes a file past its time; it only stops reading it. The system clears the caches
folder when it needs the space.

**On your server**, a store over the Redis connection you already have shares results between
every process, and with the Detoxify clients in other languages. This one is a sketch for
[RediStack](https://github.com/swift-server/RediStack) (which Vapor's Redis package uses, as
`app.redis`). It is not compiled as part of this package, so check it against the version you use:

```swift
import DetoxifySh
import RediStack

struct RedisCacheStore: CacheStore {
    let redis: RedisConnectionPool

    func get(_ key: String) async throws -> String? {
        try await redis.get(RedisKey(key), as: String.self).get()
    }

    func set(_ key: String, value: String, ttlSeconds: Int) async throws {
        try await redis.setex(RedisKey(key), to: value, expirationInSeconds: ttlSeconds).get()
    }
}

let detoxify = DetoxifyClient(cache: RedisCacheStore(redis: pool))
```

The same two commands, `GET` and `SET … EX`, work with Valkey, KeyDB and Dragonfly. A database
table does as well: keep the key, the value and the time it runs out, and read only rows whose
time has not come.

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model's name and the text (`DetoxifyClient.cacheKey(baseURL:text:model:)`). A call that
  names no model has the key of one that names `detoxify`. The value is the scores as JSON.
  A publishable key or an API key is never kept.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store.
- **A result is kept six hours** from when it was fetched: the client passes `ttlSeconds: 21600`.
  A store that wants another lifetime uses its own number.

A store never fails a call. If a read throws, or takes longer than `cacheTimeout` (default 250
milliseconds), the client calls the API; if a write does, the result is not kept. The client
stops waiting even for a store that ignores cancellation. Pass `onCacheError` to hear of it:

```swift
let detoxify = DetoxifyClient(
    cache: store,
    cacheTimeout: .milliseconds(100),
    onCacheError: { error, operation in
        logger.warning("detoxify cache \(operation.rawValue): \(error)") // .get or .set
    }
)
```

A read or write that ran out of time is a `CacheTimeoutError`. A value in the store that is not
a result is a miss, and is replaced.

## Development

From the repository's root (where `Package.swift` is), with the conformance server running:

```sh
node conformance/server.mjs &   # prints its URL
DETOXIFY_CONFORMANCE_URL=<that URL> swift test
swift run DetoxifyAnalyzeExample   # one line of JSON for DETOXIFY_TEXT
```

Without `DETOXIFY_CONFORMANCE_URL`, the conformance cases are skipped and only the unit tests run.

# DetoxifySh

The Swift client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from
one call. For server-side Swift (Vapor, Hummingbird) and any other Swift 6 code, on macOS 13 and
later and on Linux. It uses `URLSession` and async/await, and has no dependencies.

Add it to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/detoxify-sh/detoxify-clients", from: "1.0.3"),
],
targets: [
    .target(name: "App", dependencies: [
        .product(name: "DetoxifySh", package: "detoxify-clients"),
    ]),
]
```

```swift
import DetoxifySh

let detoxify = DetoxifyClient() // reads DETOXIFY_API_KEY
let result = try await detoxify.analyze("You are a wonderful person")

if result.scores.toxicity > 0.8 {
    // hold the comment for review
}
```

`result.scores` has six probabilities from 0 to 1: `toxicity`, `severeToxicity`, `obscene`,
`threat`, `insult` and `identityAttack`. Your application chooses the thresholds. `AnalyzeResult`
and `Scores` are `Codable`, with the API's names (`severe_toxicity`, `identity_attack`).

## Vapor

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
    apiKey: "dtx_…", // default: DETOXIFY_API_KEY; nil calls without a key
    baseURL: URL(string: "https://api.detoxify.sh")!, // the default
    timeout: .seconds(30), // per attempt
    maxRetries: 2,
    cache: CacheOptions(maxSize: 1000, maxAge: .seconds(6 * 60 * 60)), // the default; nil turns it off
    splitLongTexts: true, // the default; see Long texts
    session: .shared // the URLSession to send with
)
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Leaving `apiKey` out reads `DETOXIFY_API_KEY`; passing `nil`
sends no key whatever the environment holds. Keep the key on your server: this client is for
server-side code, not for apps you ship to people's devices.

Cancelling the task that calls `analyze` cancels the call, including any wait before a retry; it
then throws `CancellationError`.

## Long texts

The API takes up to 20,000 characters in one request (`DetoxifyClient.maxTextLength`). They are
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

## Errors

Everything else `analyze` and `analyzeSegments` throw is a `DetoxifyError`, with:

- `kind`: what sort of problem it is (below);
- `code`: the API's stable error code;
- `status`: the HTTP status;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `helpURL`: where to subscribe, pay or sign up;
- `retryAfter`: how long to wait, if the API said.

Branch on `kind` to handle one kind of problem:

| Kind                  | When                                                                    |
| --------------------- | ----------------------------------------------------------------------- |
| `.invalidRequest`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| `.authentication`     | The API key was not accepted.                                           |
| `.quotaExceeded`      | The free plan's month, or the anonymous day, is used up. See `helpURL`. |
| `.accountSuspended`   | Unpaid usage must be paid first. See `helpURL`.                         |
| `.rateLimit`          | Too many requests in a short time.                                      |
| `.serviceUnavailable` | The service could not answer right now.                                 |
| `.network`            | The API could not be reached, or did not answer in time.                |
| `.other`              | Anything else, such as a code newer than this client.                   |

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
half a second. Quota, suspension, key and validation errors are not retried.

A call the API served, but whose answer was lost on the way back, is charged again when it is
retried.

## Caching

The client remembers recent results in memory, so analyzing the same text again returns at once,
without calling the API or being charged. It keeps up to `maxSize` results (the least recently
used go first), each for `maxAge` after it was fetched, however often it is read. A `nil` `maxAge`
keeps results until they are pushed out. Errors are never kept, and two calls for the same text at
the same moment each call the API.

The cache belongs to the client (an actor inside it), so keep one client and share it. A request's
text can be up to 20,000 characters, so at the default size the cache holds a few tens of megabytes
at most. Turn it off with `cache: nil` (or `maxSize: 0`).

## Development

From the repository's root (where `Package.swift` is), with the conformance server running:

```sh
node conformance/server.mjs &   # prints its URL
DETOXIFY_CONFORMANCE_URL=<that URL> swift test
swift run DetoxifyAnalyzeExample   # one line of JSON for DETOXIFY_TEXT
```

Without `DETOXIFY_CONFORMANCE_URL`, the conformance cases are skipped and only the unit tests run.

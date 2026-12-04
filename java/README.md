# detoxify-client

The Java client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from one
call. Java 11 and later, blocking and `CompletableFuture`, no dependencies.

Maven:

```xml
<dependency>
  <groupId>sh.detoxify</groupId>
  <artifactId>detoxify-client</artifactId>
  <version>1.0.1</version>
</dependency>
```

Gradle: `implementation("sh.detoxify:detoxify-client:1.0.1")`.

```java
import sh.detoxify.client.AnalyzeResult;
import sh.detoxify.client.Detoxify;

Detoxify detoxify = Detoxify.create(); // reads DETOXIFY_API_KEY
AnalyzeResult result = detoxify.analyze("You are a wonderful person");

if (result.getScores().getToxicity() > 0.8) {
  // hold the comment for review
}
```

`getScores()` has six probabilities from 0 to 1: `getToxicity()`, `getSevereToxicity()`,
`getObscene()`, `getThreat()`, `getInsult()` and `getIdentityAttack()`. Your application chooses the
thresholds.

Without blocking: `detoxify.analyzeAsync(text)` returns a `CompletableFuture<AnalyzeResult>`.

## Configuration

```java
Detoxify detoxify = Detoxify.builder()
    .apiKey("dtx_…") // default: DETOXIFY_API_KEY; null calls without a key
    .baseUrl("https://api.detoxify.sh") // the default
    .timeout(Duration.ofSeconds(30)) // per attempt
    .maxRetries(2)
    .httpClient(myHttpClient) // optional: a java.net.http.HttpClient of your own
    .cache(CacheOptions.of(1000, Duration.ofHours(6))) // the default; CacheOptions.disabled() turns it off
    .splitLongTexts(true) // the default; see Long texts
    .build();
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. A client is thread-safe: make one and share it.

## Long texts

The API takes up to 20,000 characters in one request (`Detoxify.MAX_TEXT_LENGTH`, counted as
`String.length()` counts them). A longer text is sent as several requests, one after another, each
cut after a sentence where one ends in reach, otherwise after a word.

- `analyze(text)` returns one result: for each score, the highest among the segments. A text is as
  toxic as its worst part.
- `analyzeSegments(text)` returns a list with one result for each segment, in order. It is always a
  list, of one result for a text that fits in one request.

```java
List<AnalyzeResult> results = detoxify.analyzeSegments(longText);

for (AnalyzeResult result : results) {
  System.out.println(result.getScores().getToxicity());
}
```

Without blocking: `analyzeSegmentsAsync(text)` returns a `CompletableFuture<List<AnalyzeResult>>`.

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is thrown and the rest are not sent. With `.splitLongTexts(false)` a long text is
sent whole and the API refuses it with an `InvalidRequestException`.

## Errors

Everything the client throws is an unchecked `DetoxifyException` (from `analyzeAsync`, the
future fails with one). It has:

- `getCode()`: the API's stable error code;
- `getStatus()`: the HTTP status;
- `getMessage()`: for people, and it may change;
- `getDetails()`: per-field problems, on `invalid_request`;
- `getHelpUrl()`: where to subscribe, pay or sign up;
- `getRetryAfter()`: seconds, if the API said.

Catch a subclass to handle one kind of problem:

| Class                         | When                                                                         |
| ----------------------------- | ---------------------------------------------------------------------------- |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`).      |
| `AuthenticationException`     | The API key was not accepted.                                                |
| `QuotaExceededException`      | The free plan's month, or the anonymous day, is used up. See `getHelpUrl()`. |
| `AccountSuspendedException`   | Unpaid usage must be paid first. See `getHelpUrl()`.                         |
| `RateLimitException`          | Too many requests in a short time.                                           |
| `ServiceUnavailableException` | The service could not answer right now.                                      |
| `NetworkException`            | The API could not be reached, or did not answer in time.                     |

```java
try {
  detoxify.analyze(text);
} catch (QuotaExceededException e) {
  System.out.println("More at " + e.getHelpUrl());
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
used go first), each for `maxAge` after it was fetched, however often it is read. A null `maxAge`
keeps results until they are pushed out. Errors are never kept.

The cache belongs to the client and is safe to share between threads, so keep one client and
reuse it. A request's text can be up to 20,000 characters, so at the default size the cache holds
a few tens of megabytes at most. Turn it off with `CacheOptions.disabled()` (or `null`, or a `maxSize` of 0).

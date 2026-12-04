# detoxify-sh/detoxify-sh

The PHP client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from one
call. PHP 8.2 and later, with only the `curl` and `json` extensions.

```sh
composer require detoxify-sh/detoxify-sh
```

```php
use DetoxifySh\Client;

$detoxify = new Client(); // reads DETOXIFY_API_KEY
$result = $detoxify->analyze('You are a wonderful person');

if ($result->scores->toxicity > 0.8) {
    // hold the comment for review
}
```

`$result->scores` has six probabilities from 0 to 1: `toxicity`, `severeToxicity`, `obscene`,
`threat`, `insult` and `identityAttack` (`toArray()` gives them under the API's own names). Your
application chooses the thresholds.

## Configuration

```php
new Client(
    apiKey: 'dtx_…', // default: DETOXIFY_API_KEY; null calls without a key
    baseUrl: 'https://api.detoxify.sh', // the default
    timeout: 30.0, // seconds, per attempt
    maxRetries: 2,
    cache: new CacheOptions(maxSize: 1000, maxAge: 6 * 60 * 60), // the default; false turns it off
    splitLongTexts: true, // the default; see Long texts
);
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day.

## Long texts

The API takes up to 20,000 characters in one request (`Client::MAX_TEXT_LENGTH`). It counts them
in UTF-16 code units, so a character beyond U+FFFF, such as most emoji, counts as 2. That is
neither `strlen()` nor `mb_strlen()`; `DetoxifySh\Segments::length($text)` gives the count. A
longer text is sent as several requests, one after another, each cut after a sentence where one
ends in reach, otherwise after a word, and never inside a character.

- `analyze($text)` returns one result: for each score, the highest among the segments. A text is
  as toxic as its worst part.
- `analyzeSegments($text)` returns a list with one result for each segment, in order. It is always
  a list, of one result for a text that fits in one request.

```php
foreach ($detoxify->analyzeSegments($longText) as $index => $result) {
    echo $index, ' ', $result->scores->toxicity, "\n";
}
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its exception is thrown and the rest are not sent. With `splitLongTexts: false` a long text
is sent whole and the API refuses it with an `InvalidRequestException`.

## Errors

Everything the client throws is a `DetoxifySh\Exception\DetoxifyException`, with:

- `$errorCode`: the API's stable error code (`getCode()` is PHP's own, always 0);
- `$status`: the HTTP status;
- `getMessage()`: for people, and it may change;
- `$details`: per-field problems, on `invalid_request`;
- `$helpUrl`: where to subscribe, pay or sign up;
- `$retryAfter`: seconds, if the API said.

Text that is not valid UTF-8 throws `InvalidArgumentException` before any call.

Catch a subclass, in `DetoxifySh\Exception`, to handle one kind of problem:

| Class                         | When                                                                     |
| ----------------------------- | ------------------------------------------------------------------------ |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`).  |
| `AuthenticationException`     | The API key was not accepted.                                            |
| `QuotaExceededException`      | The free plan's month, or the anonymous day, is used up. See `$helpUrl`. |
| `AccountSuspendedException`   | Unpaid usage must be paid first. See `$helpUrl`.                         |
| `RateLimitException`          | Too many requests in a short time.                                       |
| `ServiceUnavailableException` | The service could not answer right now.                                  |
| `NetworkException`            | The API could not be reached, or did not answer in time.                 |

```php
use DetoxifySh\Exception\QuotaExceededException;

try {
    $detoxify->analyze($text);
} catch (QuotaExceededException $e) {
    echo "More at {$e->helpUrl}\n";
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
used go first), each for `maxAge` seconds after it was fetched, however often it is read.
`maxAge: null` keeps results until they are pushed out. Errors are never kept.

The cache belongs to the client and lives in its process's memory: for one request under
PHP-FPM, or for a worker's life under a long-running server such as RoadRunner, FrankenPHP or
Swoole. Keep one client and reuse it. A request's text can be up to 20,000 characters, so at the
default size the cache holds a few tens of megabytes at most. Turn it off with `cache: false` (or
`null`, or `maxSize: 0`).

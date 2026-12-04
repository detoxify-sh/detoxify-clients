# detoxify-sh

The Node.js client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from
one call. It works from JavaScript and TypeScript, with ES modules or `require`, on Node 18 and
later, and has no dependencies.

```sh
npm install detoxify-sh
```

```js
import { Detoxify } from "detoxify-sh";

const detoxify = new Detoxify(); // reads DETOXIFY_API_KEY
const { scores } = await detoxify.analyze("You are a wonderful person");

if (scores.toxicity > 0.8) {
  // hold the comment for review
}
```

`scores` has six probabilities from 0 to 1: `toxicity`, `severe_toxicity`, `obscene`, `threat`,
`insult` and `identity_attack`. Your application chooses the thresholds.

With CommonJS: `const { Detoxify } = require("detoxify-sh");`.

## Configuration

```js
new Detoxify({
  apiKey: "dtx_…", // default: process.env.DETOXIFY_API_KEY; null calls without a key
  baseUrl: "https://api.detoxify.sh", // the default
  timeoutMs: 30_000, // per attempt
  maxRetries: 2,
  cache: { maxSize: 1000, maxAgeMs: 6 * 60 * 60 * 1000 }, // the default; false turns it off
  splitLongTexts: true, // the default; see Long texts
});
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server: this client is for server-side
code, not for browsers.

`analyze(text, { signal })` accepts an `AbortSignal`, which also cancels any wait before a retry.

## Long texts

The API takes up to 20,000 characters in one request (`MAX_TEXT_LENGTH`, counted as JavaScript
counts a string's `length`). A longer text is sent as several requests, one after another, each
cut after a sentence where one ends in reach, otherwise after a word.

- `analyze(text)` returns one result: for each score, the highest among the segments. A text is as
  toxic as its worst part.
- `analyzeSegments(text)` returns a list with one result for each segment, in order. It is always a
  list, of one result for a text that fits in one request.

```js
const results = await detoxify.analyzeSegments(longText);

results.forEach(({ scores }, index) => console.log(index, scores.toxicity));
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is thrown and the rest are not sent. With `splitLongTexts: false` a long text is
sent whole and the API refuses it with an `InvalidRequestError`.

## Errors

Everything the client throws is a `DetoxifyError`, with:

- `code`: the API's stable error code;
- `status`: the HTTP status;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `helpUrl`: where to subscribe, pay or sign up;
- `retryAfter`: seconds, if the API said.

Catch a subclass to handle one kind of problem:

| Class                     | When                                                                    |
| ------------------------- | ----------------------------------------------------------------------- |
| `InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| `AuthenticationError`     | The API key was not accepted.                                           |
| `QuotaExceededError`      | The free plan's month, or the anonymous day, is used up. See `helpUrl`. |
| `AccountSuspendedError`   | Unpaid usage must be paid first. See `helpUrl`.                         |
| `RateLimitError`          | Too many requests in a short time.                                      |
| `ServiceUnavailableError` | The service could not answer right now.                                 |
| `NetworkError`            | The API could not be reached, or did not answer in time.                |

```js
import { QuotaExceededError } from "detoxify-sh";

try {
  await detoxify.analyze(text);
} catch (error) {
  if (error instanceof QuotaExceededError) console.log(`More at ${error.helpUrl}`);
  else throw error;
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
used go first), each for `maxAgeMs` after it was fetched, however often it is read. `maxAgeMs:
null` keeps results until they are pushed out. Errors are never kept.

The cache belongs to the client, so keep one client and reuse it. A request's text can be up
to 20,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it off with
`cache: false` (or `null`, or `maxSize: 0`).

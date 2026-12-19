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

`scores` has probabilities from 0 to 1: `toxicity`, always, and with the default model
`severe_toxicity`, `obscene`, `threat`, `insult` and `identity_attack`. Your application
chooses the thresholds. (Another model may return fewer, or one more: see Models.)

With CommonJS: `const { Detoxify } = require("detoxify-sh");`.

## Configuration

```js
new Detoxify({
  mode: "server", // or "client"; see In a browser or an app
  apiKey: "dtx_…", // default: process.env.DETOXIFY_API_KEY; null calls without a key
  model: "textdetox", // default: none, the API's own default; see Models
  baseUrl: "https://api.detoxify.sh", // the default
  timeoutMs: 30_000, // per attempt
  maxRetries: 2,
  cache: { maxSize: 1000, maxAgeMs: 6 * 60 * 60 * 1000 }, // the default; false turns it off
  splitLongTexts: true, // the default; see Long texts
});
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server. In a browser or an app, use a
publishable key instead: see the next section.

`analyze(text, { signal })` accepts an `AbortSignal`, which also cancels any wait before a retry.

## In a browser or an app

Your API key must never be in a page or an app, where anyone can read it. Your server mints a
short-lived **publishable key** with it, and the page or app calls the API directly with that.
What the publishable key uses counts against your account exactly as your own calls do.

On your server:

```js
import { Detoxify } from "detoxify-sh";

const detoxify = new Detoxify(); // reads DETOXIFY_API_KEY

// In a route only your signed-in users can reach:
const { key } = await detoxify.createPublishableKey({
  expiresIn: 600, // seconds; default 3600, at most 86400
  allowedOrigins: ["https://app.example.com"], // only pages of yours may use it
  maxUnits: 200, // the most it may use
  label: session.id, // shown beside its usage in the console; no personal data
});

response.send(key);
```

In the page or app:

```js
import { Detoxify } from "detoxify-sh";

const detoxify = new Detoxify({
  publishableKey: () => fetch("/detoxify-key").then((response) => response.text()),
});

const { scores } = await detoxify.analyze(comment);
```

Given a function, the client fetches a key when it first needs one and again when the API says
the key has expired, then repeats the request. Given a string, an expired key is an
`AuthenticationError` (`publishable_key_expired`).

In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it (an error with code
`invalid_configuration`, before anything is sent), and it cannot mint. In server mode it refuses a
publishable key the same way.

You do not have to ask for client mode: a client given a publishable key or a device key is in
it, and so is any client in a browser or in React Native. Everywhere else the default is server
mode. `mode: "server"` or `mode: "client"` says otherwise.

What each lock does:

- `expiresIn` always applies. Keep it short and let the client fetch a new key.
- `allowedOrigins` stops other websites using the key: browsers say which page is calling and a
  page cannot change that. A program can claim any origin, so it does not stop a determined
  copier; the expiry and `maxUnits` limit what one gets.
- `maxUnits` caps what one key can use.
- `deviceKey` locks the key to one device, and does stop a copier:

```js
import { createDeviceKey, Detoxify } from "detoxify-sh";

const device = await createDeviceKey(); // keep device.keyPair in IndexedDB to reuse it
const key = await fetch(`/detoxify-key?device=${device.thumbprint}`).then((r) => r.text());
// on your server: createPublishableKey({ deviceKey: thumbprintFromTheRequest })

const detoxify = new Detoxify({ publishableKey: key, deviceKey: device });
```

The device's private key cannot be read out, even by your own page, and each request is signed
with it (a `DPoP` header), so a copy of the publishable key is useless anywhere else. Device keys
need Web Crypto: any current browser on an https page, or Node 20.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

## Models

With no model named, the API scores with its default, `detoxify`: English, six scores. Name
another for every call, or for one:

```js
const detoxify = new Detoxify({ model: "textdetox" });

const { scores } = await detoxify.analyze("Ты замечательный человек");
const other = await detoxify.analyze("You are wonderful", { model: "detoxify" });
```

`textdetox` reads many languages and returns one score, `toxicity`. The other five are absent
from its result (`scores.insult` is `undefined`), so check a score is there before comparing it,
unless you only ever use one model. It needs an account on a paid plan: without one the call
throws a `PermissionDeniedError` with the code `model_not_allowed` and a `helpUrl`. It costs
more units than the default for the same text, and takes up to 1,500 characters in one request
(`MAX_TEXT_LENGTHS`), which the client splits a longer text at.

`unbiased` is English, like the default, and fairer to text that names an identity (a
religion, a race, a sexuality). It returns the six scores and a seventh,
`scores.sexual_explicit`, which no other model has. It needs no paid plan and costs the same
units, and takes up to 2,000 characters in one request.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

Results are cached for each model apart; no model named and `detoxify` named are the same
model.

## Long texts

The API takes up to 12,000 characters in one request (`MAX_TEXT_LENGTH`, counted as JavaScript
counts a string's `length`; a model may take fewer, see Models). A longer text is sent as several requests, one after another, each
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

## Asynchronous calls and webhooks

`analyze` waits for the scores. `submit` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `analyze` costs, once scored.

```js
const { id } = await detoxify.submit("You are a wonderful person", {
  environment: "production",
});
```

`environment` is one of your account's environments; `model` can be named too. Nothing is read
from or kept in the cache. `submit` sends the text whole, so one longer than the model takes is
refused by the API. For those, `submitLarge` cuts the text as `analyze` does and returns a list,
one submission for each segment, each with its own id and its own delivery. If a segment is
refused its error is thrown and the rest are not sent; the ones already taken stay taken.

### Fetching a result

```js
const result = await detoxify.getResult(id);

if (result.status === "completed") console.log(result.result.scores.toxicity);
else if (result.status === "failed") console.log(result.error.code);
// Otherwise it is "pending": not scored yet.
```

A result is kept for three days after your last call for it. After that, or for an id that is
not yours, `getResult` throws a `DetoxifyError` whose `code` is `not_found`. Fetching is free.

With no webhook to receive it (a script, a test), wait for it:

```js
const result = await detoxify.waitForResult(id, { timeoutMs: 30_000 });
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is `completed` or `failed`. If the waits would pass `timeoutMs` (60 seconds
unless you say) it throws a `DetoxifyError` whose `code` is `wait_timeout`; the result may
still come.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `verifyWebhook` checks the signature and the delivery's age, and returns
what it says. Give it the body exactly as it arrived, before any JSON parsing:

```js
import { DetoxifyError, verifyWebhook } from "detoxify-sh";

app.post("/webhooks/detoxify", express.raw({ type: "application/json" }), async (req, res) => {
  let event;

  try {
    event = await verifyWebhook(process.env.DETOXIFY_WEBHOOK_SECRET, req.headers, req.body);
  } catch (error) {
    if (error instanceof DetoxifyError && error.code === "invalid_webhook") {
      return res.sendStatus(400);
    }
    throw error;
  }

  res.sendStatus(204); // Answer within 10 seconds; do the work afterwards.

  if (event.type === "analysis.completed") {
    console.log(event.resultId, event.result.scores.toxicity);
  } else if (event.type === "analysis.failed") {
    console.log(event.resultId, event.error.code);
  }
});
```

`event.id` is the same on every retry of a delivery, so drop one you have already handled.
`event.resultId` is the id `submit` answered with. It never carries the text. To find the text
without keeping the ids you were given, compute the id from the text:

```js
import { resultId } from "detoxify-sh";

const id = await resultId(text); // or resultId(text, "unbiased")
```

`resultId` and `verifyWebhook` need no client and no key, and work wherever there is Web Crypto.

## Errors

Everything the client throws is a `DetoxifyError`, with:

- `code`: the API's stable error code;
- `status`: the HTTP status;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `helpUrl`: where to subscribe, pay or sign up;
- `retryAfter`: seconds, if the API said.

Catch a subclass to handle one kind of problem:

| Class                     | When                                                                                                                                        |
| ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| `InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                                     |
| `AuthenticationError`     | The key was not accepted, or a publishable key has expired.                                                                                 |
| `PermissionDeniedError`   | A publishable key used where it is not locked to, or a model or an asynchronous call the plan lacks (`model_not_allowed`, `plan_required`). |
| `QuotaExceededError`      | The month, the anonymous day or a publishable key's units are used up.                                                                      |
| `AccountSuspendedError`   | Unpaid usage must be paid first. See `helpUrl`.                                                                                             |
| `RateLimitError`          | Too many requests in a short time.                                                                                                          |
| `ServiceUnavailableError` | The service could not answer right now.                                                                                                     |
| `NetworkError`            | The API could not be reached, or did not answer in time.                                                                                    |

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
to 12,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it off with
`cache: false` (or `null`, or `maxSize: 0`).

### A shared cache: Redis, PostgreSQL, MariaDB and others

Memory is per process. To share results between processes or servers, give `cache` a store.
The client then keeps results there, in place of memory. You pass a connection you already
have; this package depends on no driver.

```ts
import { Detoxify } from "detoxify-sh";
import { redisStore } from "detoxify-sh/cache/redis";
import { createClient } from "redis";

const redis = await createClient({ url: process.env.REDIS_URL }).connect();
const detoxify = new Detoxify({ cache: redisStore(redis) });
```

`redisStore` takes a `redis` or `ioredis` client (single or cluster), so it works with Redis,
Valkey, KeyDB and Dragonfly.

```ts
import { sqlStore } from "detoxify-sh/cache/sql";
import pg from "pg";

const pool = new pg.Pool({ connectionString: process.env.DATABASE_URL });
const cache = sqlStore(pool, { dialect: "postgres" }); // or "mysql" (MariaDB too), "sqlite"

await cache.createTable(); // once; or put sqlStatements({ dialect }).createTable in a migration
const detoxify = new Detoxify({ cache });
```

`sqlStore` takes a `pg`, `mysql2/promise` or `mariadb` connection or pool, or a `node:sqlite`
or `better-sqlite3` database. It uses one table, `detoxify_cache` (`table` names another),
and never creates it unasked. Rows past their time are never read; call
`cache.purgeExpired()` from a scheduled job to delete them.

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model and the text. A call that names no model and one that names `detoxify` share a
  key. The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store.
- **A result is kept six hours** from when it was fetched. `ttlSeconds` on either store
  changes that.

A store never fails a call. If a read fails, or takes longer than `cacheTimeoutMs` (default
250), the client calls the API; if a write does, the result is not kept. Pass `onCacheError`
to hear of it:

```ts
new Detoxify({
  cache: redisStore(redis),
  cacheTimeoutMs: 100,
  onCacheError: (error, operation) => console.warn("detoxify cache", operation, error),
});
```

Anything else is two functions:

```ts
import type { CacheStore } from "detoxify-sh";

const store: CacheStore = {
  get: (key) => memcached.get(key), // a string, or null
  set: (key, value, ttlSeconds) => memcached.set(key, value, ttlSeconds),
};
```

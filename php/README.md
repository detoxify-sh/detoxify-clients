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
application chooses the thresholds. Another [model](#models) may give only `toxicity`; the
others are then null.

## Configuration

```php
new Client(
    apiKey: 'dtx_…', // default: DETOXIFY_API_KEY; null calls without a key
    baseUrl: 'https://api.detoxify.sh', // the default
    timeout: 30.0, // seconds, per attempt
    maxRetries: 2,
    cache: new CacheOptions(maxSize: 1000, maxAge: 6 * 60 * 60), // the default; false turns it off; or a store
    splitLongTexts: true, // the default; see Long texts
    model: null, // the default: the API's default model; see Models
    publishableKey: null, // client mode: a publishable key, or a Closure that fetches one
    mode: null, // 'server' or 'client'; default: 'client' with a publishableKey, else 'server'
);
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server. A browser or an app gets a
publishable key instead: see the next section.

## For a browser or an app

Your API key must never be in a page or an app, where anyone can read it. Your server mints a
short-lived **publishable key** with it, and the page or app calls the API directly with that.
What the publishable key uses counts against your account exactly as your own calls do.

```php
use DetoxifySh\Client;

$detoxify = new Client(); // reads DETOXIFY_API_KEY

// In a route only your signed-in users can reach:
$publishable = $detoxify->createPublishableKey(
    expiresIn: 600, // seconds; default 3600, at most 86400
    allowedOrigins: ['https://app.example.com'], // only pages of yours may use it
    maxUnits: 200, // the most it may use
    label: session_id(), // shown beside its usage in the console; no personal data
);

header('Content-Type: text/plain');
echo $publishable->key;
```

The result also has `$id`, `$expiresAt` (the API's ISO 8601 string) and the locks as the API
applied them (`$allowedOrigins`, `$deviceKey`, `$maxUnits`, `$label`, each null when not set).
Minting is free, is retried like any call, and is never cached.

What each lock does:

- `expiresIn` always applies. Keep it short and let the page or app fetch a new key.
- `allowedOrigins` stops other websites using the key: browsers say which page is calling and a
  page cannot change that. A program can claim any origin, so it does not stop a determined
  copier; the expiry and `maxUnits` limit what one gets.
- `maxUnits` caps what one key can use.
- `deviceKey` locks the key to one device, and does stop a copier. The app makes a device key
  with one of the clients that run on devices and sends you its thumbprint; pass that string as
  `deviceKey`. Each request the app makes is then signed by its device.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

### Client mode

PHP seldom runs anywhere but your server. Where it does (a command-line tool or desktop program
on someone else's machine), give the client a publishable key, not your API key:

```php
$detoxify = new Client(
    publishableKey: fn (): string => file_get_contents('https://app.example.com/detoxify-key'),
);

$result = $detoxify->analyze($comment);
```

Given a `Closure`, the client fetches a key when it first needs one and again when the API says
the key has expired, then repeats the request. What the function throws reaches you unchanged.
Given a string, an expired key is an `AuthenticationException` (`publishable_key_expired`). A
string is always a key, never a function's name: wrap any other callable as `$callable(...)`.

A client given a publishable key is in client mode without being told; `mode` exists to say
otherwise. In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it (a `DetoxifyException`
with `$errorCode` `invalid_configuration`, before anything is sent), and it cannot mint. In
server mode it refuses a publishable key the same way. This client does not sign requests for a
device-locked key.

## Models

The API scores with its default model, `detoxify`, unless you name another: for every call of a
client, or for one call, which wins over the client's.

```php
$detoxify = new Client(model: 'textdetox');

$result = $detoxify->analyze('Ты замечательный человек');
$result->scores->toxicity; // 0.0012
$result->scores->insult; // null: this model does not give it

$detoxify->analyze($comment, model: 'detoxify'); // this call only
```

`textdetox` reads many languages and returns only `toxicity`. The other five scores are null,
and `toArray()` leaves them out, so check for null before comparing one with a threshold.
`$result->model` says which model scored the text.

- It needs a paid plan. Without one the call throws a `PermissionDeniedException` with
  `$errorCode` `model_not_allowed`, and `$helpUrl` says where to subscribe.
- A request to it costs more units than one to the default model.
- Its longest text is 1,500 characters (`Client::MAX_TEXT_LENGTHS`); the client splits a longer
  one, as described next.

`unbiased` is English, like the default, and fairer to text that names an identity (a
religion, a race, a sexuality). It returns the six scores and a seventh,
`$result->scores->sexualExplicit` (`sexual_explicit` in `toArray()`), which no other model has,
so it is null from them. It needs no paid plan and costs the same units, and takes up to 2,000
characters in one request.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

A name the client does not know is sent as it is, so a model added to the API later needs no
new version of this package. Results are cached per model.

## Long texts

The API takes up to 12,000 characters in one request (`Client::MAX_TEXT_LENGTH`), or the named
model's own limit where that is lower. It counts them
in UTF-16 code units, so a character beyond U+FFFF, such as most emoji, counts as 2. That is
neither `strlen()` nor `mb_strlen()`; `DetoxifySh\Segments::length($text)` gives the count. A
longer text is sent as several requests, one after another, each cut after a sentence where one
ends in reach, otherwise after a word, and never inside a character.

- `analyze($text)` returns one result: for each score the model gives, the highest among the
  segments. A text is as toxic as its worst part.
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

## Asynchronous calls and webhooks

`analyze` waits for the scores. `submit` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `analyze` costs, once scored.

```php
$submission = $detoxify->submit('You are a wonderful person', 'production');
$submission->id; // the result's id
```

The second argument is one of your account's environments; `model:` can be named too. Nothing
is read from or kept in the cache. `submit` sends the text whole, so one longer than the model
takes is refused by the API. For those, `submitLarge` cuts the text as `analyze` does and
returns a list, one `Submission` for each segment, each with its own id and its own delivery. If
a segment is refused its exception is thrown and the rest are not sent; the ones already taken
stay taken.

### Fetching a result

```php
use DetoxifySh\AsyncResult;

$result = $detoxify->getResult($submission->id);

if ($result->status === AsyncResult::COMPLETED) {
    echo $result->result->scores->toxicity, "\n";
} elseif ($result->status === AsyncResult::FAILED) {
    echo $result->error->code, "\n";
}
// Otherwise it is AsyncResult::PENDING: not scored yet.
```

`$result` is null unless the status is `completed`, and `$error` is null unless it is `failed`.
A failed result is returned, not thrown. A result is kept for three days after your last call
for it. After that, or for an id that is not yours, `getResult` throws a `DetoxifyException`
whose `$errorCode` is `not_found`. Fetching is free.

With no webhook to receive it (a script, a test), wait for it:

```php
$result = $detoxify->waitForResult($submission->id, timeout: 30.0); // seconds
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is `completed` or `failed`. If the waits would pass `timeout` (60 seconds
unless you say) it throws a `DetoxifyException` whose `$errorCode` is `wait_timeout`; the
result may still come.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `Webhooks::verifyWebhook` checks the signature and the delivery's age, and
returns what it says. Give it the body exactly as it arrived, before any JSON parsing. In
Laravel:

```php
use DetoxifySh\Exception\DetoxifyException;
use DetoxifySh\Webhooks;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\Route;

Route::post('/webhooks/detoxify', function (Request $request) {
    try {
        $event = Webhooks::verifyWebhook(
            config('services.detoxify.webhook_secret'),
            $request->headers->all(),
            $request->getContent(), // the raw body
        );
    } catch (DetoxifyException $e) {
        if ($e->errorCode === 'invalid_webhook') {
            return response()->noContent(400);
        }
        throw $e;
    }

    // Answer within 10 seconds; do the work afterwards.
    dispatch(function () use ($event) {
        if ($event->type === 'analysis.completed') {
            logger()->info("{$event->resultId} {$event->result->scores->toxicity}");
        } elseif ($event->type === 'analysis.failed') {
            logger()->info("{$event->resultId} {$event->error->code}");
        }
    })->afterResponse();

    return response()->noContent(); // 204
});
```

Without a framework, the headers are `getallheaders()` and the body is
`file_get_contents('php://input')`. `$headers` takes names in any case, each with a string or a
list of strings, so PSR-7's `getHeaders()` works too. `tolerance:` sets how old a delivery may
be, in seconds (300 unless you say).

`$event->id` is the same on every retry of a delivery, so drop one you have already handled.
`$event->resultId` is the id `submit` answered with. It never carries the text. To find the text
without keeping the ids you were given, compute the id from the text:

```php
$id = Webhooks::resultId($text); // or Webhooks::resultId($text, 'unbiased')
```

`Webhooks::resultId` and `Webhooks::verifyWebhook` are static: they need no client and no key.

## Errors

Everything the client throws is a `DetoxifySh\Exception\DetoxifyException`, with:

- `$errorCode`: the API's stable error code (`getCode()` is PHP's own, always 0), or
  `invalid_configuration` for a client set up in a way it refuses, `invalid_webhook` for a
  delivery that is not genuine, `wait_timeout` for a result that did not come in time;
- `$status`: the HTTP status, or null when nothing was sent or nothing came back;
- `getMessage()`: for people, and it may change;
- `$details`: per-field problems, on `invalid_request`;
- `$helpUrl`: where to subscribe, pay or sign up;
- `$retryAfter`: seconds, if the API said.

Text that is not valid UTF-8 throws `InvalidArgumentException` before any call.

Catch a subclass, in `DetoxifySh\Exception`, to handle one kind of problem:

| Class                         | When                                                                                                                                        |
| ----------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| `InvalidRequestException`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                                     |
| `AuthenticationException`     | The key was not accepted, or a publishable key has expired.                                                                                 |
| `PermissionDeniedException`   | A publishable key from the wrong origin or device, or a model or an asynchronous call off your plan (`model_not_allowed`, `plan_required`). |
| `QuotaExceededException`      | The month, the anonymous day or a publishable key's units are used up.                                                                      |
| `AccountSuspendedException`   | Unpaid usage must be paid first. See `$helpUrl`.                                                                                            |
| `RateLimitException`          | Too many requests in a short time.                                                                                                          |
| `ServiceUnavailableException` | The service could not answer right now.                                                                                                     |
| `NetworkException`            | The API could not be reached, or did not answer in time.                                                                                    |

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
Swoole. Keep one client and reuse it. A request's text can be up to 12,000 characters, so at the
default size the cache holds a few tens of megabytes at most. Turn it off with `cache: false` (or
`null`, or `maxSize: 0`).

### A shared cache: Redis, PostgreSQL, MariaDB and others

Memory is per process, and under PHP-FPM a process's memory lasts one request. To share results
between requests, processes or servers, give `cache` a store. The client then keeps results
there, in place of memory. You pass a connection you already have; this package depends on no
driver.

```php
use DetoxifySh\Cache\RedisStore;
use DetoxifySh\Client;

$redis = new Redis();
$redis->connect('127.0.0.1', 6379, 0.25); // seconds to connect
$redis->setOption(Redis::OPT_READ_TIMEOUT, 0.25); // seconds to answer

$detoxify = new Client(cache: new RedisStore($redis));
```

`RedisStore` takes the phpredis extension's `Redis` or `RedisCluster`, or a `Predis\Client`, so
it works with Redis, Valkey, KeyDB and Dragonfly.

```php
use DetoxifySh\Cache\SqlStore;

$pdo = new PDO('pgsql:host=localhost;dbname=app', 'app', $password);
$cache = new SqlStore($pdo, SqlStore::POSTGRES); // or SqlStore::MYSQL (MariaDB too), SqlStore::SQLITE

$cache->createTable(); // once; or put SqlStore::statements(SqlStore::POSTGRES)['createTable'] in a migration
$detoxify = new Client(cache: $cache);
```

`SqlStore` takes a `PDO` connection. It uses one table, `detoxify_cache` (`table:` names
another), and never creates it unasked. Rows past their time are never read; call
`$cache->purgeExpired()` from a scheduled job to delete them.

Your framework's own cache works too, if it is a PSR-16 cache (`Psr\SimpleCache\CacheInterface`:
Symfony's `Psr16Cache`, Laravel's `Cache::store()`):

```php
use DetoxifySh\Cache\Psr16Store;

$detoxify = new Client(cache: new Psr16Store($cache));
```

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model and the text. A call that names no model and one that names `detoxify` share a
  key. The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store. `Psr16Store` is the exception: PSR-16 does not allow `:` in a key, so its
  keys are `detoxify.v4.` and the hash (76 characters), and your cache may
  add a prefix of its own.
- **A result is kept six hours** from when it was fetched. `ttlSeconds:` on any store changes
  that.

A store never fails a call. If a read throws, the client calls the API; if a write throws, the
result is not kept. Pass `onCacheError` to hear of it:

```php
$detoxify = new Client(
    cache: new RedisStore($redis),
    cacheTimeout: 0.1, // seconds; default 0.25
    onCacheError: fn (Throwable $error, string $operation) => error_log("detoxify cache $operation: {$error->getMessage()}"),
);
```

**The time limit works differently in PHP.** PHP cannot abandon a call that is waiting on a
socket, so the client cannot cut a slow store short. Give your connection its own timeout, and
a store that hangs then throws, which is a miss:

- phpredis: the connect timeout, and `Redis::OPT_READ_TIMEOUT`, as above.
- Predis: the `timeout` and `read_write_timeout` connection parameters.
- PostgreSQL: `$pdo->exec("SET statement_timeout = '250ms'")`.
- MariaDB: `$pdo->exec('SET max_statement_time = 0.25')`. MySQL has no limit for writes.
- SQLite: `$pdo->setAttribute(PDO::ATTR_TIMEOUT, 1)`, whole seconds to wait for a lock.
- `PDO::ATTR_TIMEOUT` for PostgreSQL and MariaDB limits connecting only.

`cacheTimeout` is what the client itself can do: a read or write that took longer is reported
to `onCacheError`, so you learn that your store is slow. By then it has answered, and what it
answered is used.

Anything else is two methods:

```php
use DetoxifySh\CacheStore;

final class MemcachedStore implements CacheStore
{
    public function __construct(private Memcached $memcached) {}

    public function get(string $key): ?string
    {
        $value = $this->memcached->get($key);

        return is_string($value) ? $value : null;
    }

    public function set(string $key, string $value, int $ttlSeconds): void
    {
        $this->memcached->set($key, $value, $ttlSeconds);
    }
}
```

# detoxify-sh

The Python client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from
one call. Synchronous and asyncio, fully typed, on Python 3.10 and later.

```sh
pip install detoxify-sh
```

```python
from detoxify_sh import Detoxify

detoxify = Detoxify()  # reads DETOXIFY_API_KEY
result = detoxify.analyze("You are a wonderful person")

if result.scores.toxicity > 0.8:
    ...  # hold the comment for review
```

`result.scores` has probabilities from 0 to 1: `toxicity`, always, and with the default model
`severe_toxicity`, `obscene`, `threat`, `insult` and `identity_attack`. Your application
chooses the thresholds. Another model may return only `toxicity`: see [Models](#models).

With asyncio:

```python
from detoxify_sh import AsyncDetoxify

async with AsyncDetoxify() as detoxify:
    result = await detoxify.analyze(text)
```

## Configuration

```python
Detoxify(
    "dtx_…",  # default: DETOXIFY_API_KEY; None calls without a key
    mode=None,  # "server" or "client"; by default "client" when given a publishable key
    publishable_key=None,  # client mode: a dtxp_… key, or a function that fetches one
    model=None,  # the model to score with; by default the API's own. See Models
    base_url="https://api.detoxify.sh",  # the default
    timeout=30.0,  # seconds, per attempt
    max_retries=2,
    cache=CacheOptions(max_size=1000, max_age=6 * 60 * 60),  # the default; False turns it off
    cache_timeout=0.25,  # seconds a cache store may take; see A shared cache
    on_cache_error=None,  # a function told when a cache store fails
    split_long_texts=True,  # the default; see Long texts
    http_client=None,  # an httpx.Client of your own (httpx.AsyncClient for AsyncDetoxify)
)
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. A client holds a connection pool: make one and reuse it, and
close it (or use `with`) when done. Keep the key on your server. For a browser or an app, mint a
publishable key instead: see the next section.

## Models

The API scores with its default model, `original`, unless a request names another. Name one for
every call of a client, or for one call, which wins over the client's:

```python
detoxify = Detoxify(model="textdetox")
result = detoxify.analyze("Ты замечательный человек")

detoxify.analyze(text, model="original")  # this call only
```

`analyze_segments` takes `model` too, and so do both methods of `AsyncDetoxify`.
`detoxify.model` is the client's model, `None` when it names none.

- **`textdetox` reads many languages and returns only `toxicity`.** The other five scores are
  `None`, so check for that before comparing one:

  ```python
  scores = detoxify.analyze(text, model="textdetox").scores

  if scores.toxicity > 0.8 or (scores.insult is not None and scores.insult > 0.8):
      ...
  ```

  `original` returns all six.

- **It needs a paid plan and costs more units for each request.** Without one
  the call raises a `PermissionDeniedError` with the code `model_not_allowed`; its
  `help_url` is where to subscribe.
- **Its longest text is 1,500 characters**, where `original` takes 12,000. The client splits a
  longer one, as [Long texts](#long-texts) describes; `MAX_TEXT_LENGTHS` has each model's limit.

`unbiased` is English, like the default, and fairer to text that names an identity (a
religion, a race, a sexuality). It returns the six scores and a seventh,
`scores.sexual_explicit`, which no other model has (so it is `None` from them). It needs no
paid plan and costs the same units, and takes up to 2,000 characters in one request.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

A model's name is sent as you give it, so one newer than this client works too: its text is
split at 12,000 characters, and its result has `toxicity` and whichever other scores it returns.
The cache keeps each model's result for a text apart.

## Publishable keys

Your API key must never be in a page or an app, where anyone can read it. Your server mints a
short-lived **publishable key** with it, and the page or app calls the API directly with that.
What the publishable key uses counts against your account exactly as your own calls do.

On your server:

```python
from detoxify_sh import Detoxify

detoxify = Detoxify()  # reads DETOXIFY_API_KEY

# In a route only your signed-in users can reach:
publishable = detoxify.create_publishable_key(
    expires_in=600,  # seconds; default 3600, at most 86400
    allowed_origins=["https://app.example.com"],  # only pages of yours may use it
    max_units=200,  # the most it may use
    label=session_id,  # shown beside its usage in the console; no personal data
)

return publishable.key  # dtxp_…: send this to the page or app
```

`AsyncDetoxify` has it too (`await detoxify.create_publishable_key(...)`). The result is a frozen
`PublishableKey` with `id`, `key`, `expires_at` (the API's ISO 8601 string), `allowed_origins`,
`device_key`, `max_units` and `label`; what was not set is `None`. Minting is retried like
`analyze` and never cached.

What each lock does:

- `expires_in` always applies. Keep it short and let the client fetch a new key.
- `allowed_origins` stops other websites using the key: browsers say which page is calling and a
  page cannot change that. A program can claim any origin, so it does not stop a determined
  copier; the expiry and `max_units` limit what one gets.
- `max_units` caps what one key can use.
- `device_key` locks the key to one device, and does stop a copier. It is the thumbprint of a
  key pair the app made and keeps, which the app sends to your server; each of its requests is
  then signed with that pair. The clients for browsers and devices make the pair and sign; this
  one passes the thumbprint on when minting and does not sign requests itself, so a Python
  program cannot use a device-locked key.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

### In a Python app on someone else's machine

A desktop or command-line program you hand to your users is in the same position as a page: give
it a publishable key, or better a function that fetches one from your own server.

```python
import httpx
from detoxify_sh import Detoxify


def fetch_key() -> str:
    # Your own server's route, which calls create_publishable_key for this user.
    return httpx.get("https://app.example.com/detoxify-key", headers=session_headers).text


detoxify = Detoxify(publishable_key=fetch_key)
result = detoxify.analyze(comment)
```

Given a function, the client calls it when it first needs a key and again when the API says the
key has expired, then repeats the request at once. Threads that need a key together share one
call of it. What it raises reaches the caller of `analyze` unchanged, and it is asked again on
the next call. With `AsyncDetoxify` the function may be a coroutine function. Given a string, an
expired key is an `AuthenticationError` (`publishable_key_expired`).

A client given a publishable key is in client mode without being told; `mode` exists to say
otherwise. In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it (a `DetoxifyError` with
code `invalid_configuration`, before anything is sent), and it cannot mint. In server mode it
refuses a publishable key the same way.

## Long texts

The API takes up to 12,000 characters in one request (`MAX_TEXT_LENGTH`), and fewer for some
models (`MAX_TEXT_LENGTHS`; see [Models](#models)). They are counted in
UTF-16 code units, so a character beyond U+FFFF, such as an emoji, counts as two, and a text
with any can be over the limit while `len(text)` is under it. A longer text is sent as several
requests, one after another, each cut after a sentence where one ends in reach, otherwise after
a word.

- `analyze(text)` returns one result: for each score the model returns, the highest among the
  segments. A text is as toxic as its worst part.
- `analyze_segments(text)` returns a list with one result for each segment, in order. It is
  always a list, of one result for a text that fits in one request.

```python
for index, result in enumerate(detoxify.analyze_segments(long_text)):
    print(index, result.scores.toxicity)
```

`AsyncDetoxify` has both too (`await detoxify.analyze_segments(long_text)`), and also sends the
segments one after another.

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is raised and the rest are not sent. With `split_long_texts=False` a long text
is sent whole and the API refuses it with an `InvalidRequestError`.

## Asynchronous calls and webhooks

`analyze` waits for the scores. `submit` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `analyze` costs, once scored.

```python
submission = detoxify.submit("You are a wonderful person", environment="production")
submission.id  # the id its result will have
```

`environment` is one of your account's environments, and must be named; `model` can be named
too. Nothing is read from or kept in the cache. `submit` sends the text whole, so one longer than
the model takes is refused by the API. For those, `submit_large` cuts the text as `analyze` does
and returns a list, one submission for each segment, each with its own id and its own delivery.
If a segment is refused its error is raised and the rest are not sent; the ones already taken
stay taken.

`AsyncDetoxify` has all of these too: `await detoxify.submit(text, environment="production")`.

### Fetching a result

```python
result = detoxify.get_result(submission.id)

if result.status == "completed":
    print(result.result.scores.toxicity)
elif result.status == "failed":
    print(result.error.code)
# Otherwise it is "pending": not scored yet.
```

A result is kept for three days after your last call for it. After that, or for an id that is
not yours, `get_result` raises a `DetoxifyError` whose `code` is `not_found`. Fetching is free.

With no webhook to receive it (a script, a test), wait for it:

```python
result = detoxify.wait_for_result(submission.id, timeout=30)
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is `completed` or `failed`. If the waits would pass `timeout` (60 seconds
unless you say) it raises a `DetoxifyError` whose `code` is `wait_timeout`; the result may still
come.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `verify_webhook` checks the signature and the delivery's age, and returns
what it says. Give it the body exactly as it arrived, before any JSON parsing. With Flask:

```python
import os

from flask import Flask, request

from detoxify_sh import DetoxifyError, verify_webhook

app = Flask(__name__)


@app.post("/webhooks/detoxify")
def detoxify_webhook():
    try:
        event = verify_webhook(
            os.environ["DETOXIFY_WEBHOOK_SECRET"], request.headers, request.get_data()
        )
    except DetoxifyError as error:
        if error.code == "invalid_webhook":
            return "", 400
        raise

    # Answer within 10 seconds: hand the event to a queue or a thread, and do the work there.
    jobs.put(event)
    return "", 204


def work(event):
    if event.type == "analysis.completed":
        print(event.result_id, event.result.scores.toxicity)
    elif event.type == "analysis.failed":
        print(event.result_id, event.error.code)
```

`headers` can be whatever your framework has: a dict, Flask's, Django's or Starlette's
`request.headers`, `http.server`'s `self.headers`, or ASGI's list of pairs. The body can be bytes
or a str. `tolerance` is how old a delivery may be, in seconds (300 unless you say).

`event.id` is the same on every retry of a delivery, so drop one you have already handled.
`event.result_id` is the id `submit` answered with. It never carries the text. To find the text
without keeping the ids you were given, compute the id from the text:

```python
from detoxify_sh import result_id

id = result_id(text)  # or result_id(text, "unbiased")
```

`result_id` and `verify_webhook` need no client and no key.

## Errors

Everything the client raises is a `DetoxifyError`, with:

- `code`: the API's stable error code (`invalid_configuration` for a client set up in a way it
  refuses, found before anything is sent; `invalid_webhook` from `verify_webhook`; `wait_timeout`
  from `wait_for_result`);
- `status`: the HTTP status;
- `str(error)`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `help_url`: where to subscribe, pay or sign up;
- `retry_after`: seconds, if the API said.

Catch a subclass to handle one kind of problem:

| Class                     | When                                                                                                                                       |
| ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                                    |
| `AuthenticationError`     | The key was not accepted, or a publishable key has expired.                                                                                |
| `PermissionDeniedError`   | A publishable key used where it is not allowed, or a model or an asynchronous call your plan lacks (`model_not_allowed`, `plan_required`). |
| `QuotaExceededError`      | The month, the anonymous day or a publishable key's units are used up.                                                                     |
| `AccountSuspendedError`   | Unpaid usage must be paid first. See `help_url`.                                                                                           |
| `RateLimitError`          | Too many requests in a short time.                                                                                                         |
| `ServiceUnavailableError` | The service could not answer right now.                                                                                                    |
| `NetworkError`            | The API could not be reached, or did not answer in time.                                                                                   |

```python
from detoxify_sh import QuotaExceededError

try:
    detoxify.analyze(text)
except QuotaExceededError as error:
    print(f"More at {error.help_url}")
```

## Retries

These are retried up to `max_retries` times:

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
without calling the API or being charged. It keeps up to `max_size` results (the least recently
used go first), each for `max_age` seconds after it was fetched, however often it is read.
`max_age=None` keeps results until they are pushed out. Errors are never kept.

```python
from detoxify_sh import CacheOptions, Detoxify

detoxify = Detoxify(cache=CacheOptions(max_size=10_000, max_age=24 * 60 * 60))
```

The cache belongs to the client and is safe to share between threads, so keep one client and
reuse it. A request's text can be up to 12,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it off with `cache=False` (or `None`, or `max_size=0`).

### A shared cache: Redis, PostgreSQL, MariaDB and others

Memory is per process. To share results between processes or servers, give `cache` a store.
The client then keeps results there, in place of memory. You pass a connection you already
have; this package depends on no driver.

```python
import os

import redis
from detoxify_sh import Detoxify
from detoxify_sh.cache import RedisStore

client = redis.Redis.from_url(os.environ["REDIS_URL"], socket_timeout=0.25)
detoxify = Detoxify(cache=RedisStore(client))
```

`RedisStore` takes a redis-py client (`redis.Redis` or `redis.RedisCluster`), so it works with
Redis, Valkey, KeyDB and Dragonfly. With `AsyncDetoxify`, use `AsyncRedisStore` and a
`redis.asyncio.Redis`.

```python
import os

import psycopg
from detoxify_sh import Detoxify
from detoxify_sh.cache import SQLStore

connection = psycopg.connect(os.environ["DATABASE_URL"], autocommit=True)
cache = SQLStore(connection, dialect="postgres")  # or "mysql" (MariaDB too), "sqlite"

cache.create_table()  # once; or put cache.statements.create_table in a migration
detoxify = Detoxify(cache=cache)
```

`SQLStore` takes a DB-API connection: psycopg, psycopg2, sqlite3, mysqlclient, PyMySQL or
mariadb. It uses one table, `detoxify_cache` (`table` names another), and never creates it
unasked. Rows past their time are never read; call `cache.purge_expired()` from a scheduled
job to delete them.

- **Give the store a connection of its own.** It commits after each statement unless the
  connection is in autocommit, which would also commit work of yours on the same connection.
  It uses the connection from one thread at a time.
- **For a pool, pass a function** in place of the connection. It is called for each
  statement and returns a connection, or a context manager that lends one, such as
  psycopg_pool's: `SQLStore(pool.connection, dialect="postgres")`.
- **Values are marked `?` for SQLite and `%s` for the others.** If your driver wants
  something else, name its `paramstyle`: `"qmark"`, `"format"`, `"pyformat"` or `"numeric"`.

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model and the text. A request that names no model and one that names `original` share
  a key. The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store.
- **A result is kept six hours** from when it was fetched. `ttl_seconds` on any of these
  stores changes that.

A store never fails a call. If a read fails, the client calls the API; if a write fails, the
result is not kept. Pass `on_cache_error` to hear of it:

```python
import logging

detoxify = Detoxify(
    cache=RedisStore(client),
    cache_timeout=0.1,
    on_cache_error=lambda error, operation: logging.warning("detoxify cache %s: %r", operation, error),
)
```

`cache_timeout` is how long one read or write may take, in seconds (default 0.25).

- **`AsyncDetoxify` enforces it.** A read that takes longer is abandoned and the API is
  called; a write that takes longer is dropped. Both are reported as a `TimeoutError`.
- **`Detoxify` cannot abandon a call it is waiting for, so give your driver the limit too**:
  redis-py's `socket_timeout=0.25`, PostgreSQL's `options="-c statement_timeout=250"`,
  PyMySQL's `read_timeout` and `write_timeout`. The driver's error is then a miss like any
  other. A store call that outlasts `cache_timeout` anyway is reported to `on_cache_error`,
  and its answer is still used.

Anything else is a class with two methods:

```python
class MemcachedStore:  # for a pymemcache client
    def __init__(self, client):
        self.client = client

    def get(self, key):  # a str, or None
        value = self.client.get(key)
        return value.decode() if value else None

    def set(self, key, value, ttl_seconds):
        self.client.set(key, value, expire=ttl_seconds)


detoxify = Detoxify(cache=MemcachedStore(memcached))
```

For `AsyncDetoxify`, make them coroutines. There is no async SQL store, because async drivers
differ too much, but one is short to write with the store's statements. For psycopg:

```python
import time

import psycopg
from detoxify_sh import AsyncDetoxify
from detoxify_sh.cache import sql_statements

sql = sql_statements("postgres")


class PostgresStore:
    def __init__(self, connection):  # a psycopg.AsyncConnection with autocommit=True
        self.connection = connection

    async def get(self, key):
        cursor = await self.connection.execute(sql.get, (key, int(time.time())))
        row = await cursor.fetchone()
        return row[0] if row else None

    async def set(self, key, value, ttl_seconds):
        await self.connection.execute(sql.set, (key, value, int(time.time()) + ttl_seconds))


connection = await psycopg.AsyncConnection.connect(url, autocommit=True)
await connection.execute(sql.create_table)  # once
detoxify = AsyncDetoxify(cache=PostgresStore(connection))
```

A store with plain methods also works with `AsyncDetoxify`, but it is waited for and holds up
the event loop meanwhile.

# detoxify-sh

The Ruby client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from one
call. Ruby 3.2 and later, no dependencies, with RBS signatures.

```sh
gem install detoxify-sh
# or, in a Gemfile:
gem "detoxify-sh"
```

```ruby
require "detoxify_sh"

detoxify = DetoxifySh::Client.new # reads DETOXIFY_API_KEY
result = detoxify.analyze("You are a wonderful person")

hold_for_review(comment) if result.scores.toxicity > 0.8
```

`result.scores` has probabilities from 0 to 1: `toxicity`, always, and with the default model
`severe_toxicity`, `obscene`, `threat`, `insult` and `identity_attack`. Your application
chooses the thresholds. Another model may return only `toxicity`: see Choosing a model.

## Configuration

```ruby
DetoxifySh::Client.new(
  mode: nil, # :server or :client; by default :client when given a publishable key
  api_key: "dtx_…", # default: ENV["DETOXIFY_API_KEY"]; nil calls without a key
  base_url: "https://api.detoxify.sh", # the default
  timeout: 30, # seconds, per attempt
  max_retries: 2,
  cache: { max_size: 1000, max_age: 6 * 60 * 60 }, # the default; false turns it off; or a store
  cache_timeout: 0.25, # seconds, for each read or write of a store; see A shared cache
  on_cache_error: nil, # called with the error and :get or :set when a store fails
  split_long_texts: true, # the default; see Long texts
  model: nil # the default, the API's own; see Choosing a model
)
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server. For a browser or an app, mint a
publishable key instead: see the next section. A client holds no connection between calls and is safe to
share between threads.

## In a browser or an app

Your API key must never be in a page or an app, where anyone can read it. Your server mints a
short-lived **publishable key** with it, and the page or app calls the API directly with that.
What the publishable key uses counts against your account exactly as your own calls do.

On your server (`mode: :server`, the default), in a route only your signed-in users can reach:

```ruby
detoxify = DetoxifySh::Client.new # reads DETOXIFY_API_KEY

publishable = detoxify.create_publishable_key(
  expires_in: 600, # seconds; default 3600, at most 86400
  allowed_origins: ["https://app.example.com"], # only pages of yours may use it
  max_units: 200, # the most it may use
  label: session.id # shown beside its usage in the console; no personal data
)

render plain: publishable.key
```

It returns a `DetoxifySh::PublishableKey` with `id`, `key`, `expires_at` (the API's ISO 8601
string) and the locks it was given (`allowed_origins`, `device_key`, `max_units`, `label`), each
`nil` when not set. Minting is retried like `analyze` and costs nothing.

What each lock does:

- `expires_in` always applies. Keep it short and let the client fetch a new key.
- `allowed_origins` stops other websites using the key: browsers say which page is calling and a
  page cannot change that. A program can claim any origin, so it does not stop a determined
  copier; the expiry and `max_units` limit what one gets.
- `max_units` caps what one key can use.
- `device_key` locks the key to one device, and does stop a copier. The app makes a device key,
  sends your server its thumbprint, and signs each request with it; pass that thumbprint here.
  The clients for browsers and devices make the key and sign the requests. This one does not, so
  it cannot use a key locked to a device.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

### A Ruby program on someone else's machine

A Ruby program you hand to other people (a command-line or desktop tool) is in the page's
position: it must not carry your API key. Give it a way to fetch a publishable key from your
server:

```ruby
detoxify = DetoxifySh::Client.new(
  publishable_key: -> { Net::HTTP.get(URI("https://app.example.com/detoxify-key")) }
)

result = detoxify.analyze(comment)
```

`publishable_key` is the key itself, or anything that responds to `call` and returns one. Given a
callable, the client fetches a key when it first needs one and again when the API says the key
has expired, then repeats the request; threads calling together share one fetch, and what the
callable raises reaches the caller unchanged. Given a String, an expired key is an
`AuthenticationError` (`publishable_key_expired`).

A client given a publishable key is in client mode without being told; `mode:` exists to say
otherwise. In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it (a `DetoxifyError` with
code `invalid_configuration`, before anything is sent), and it cannot mint. In server mode it
refuses a publishable key the same way.

## Choosing a model

With no model named, the API scores with its default model, `original`. Name another for every
call of a client, or for one call, which wins over the client's:

```ruby
detoxify = DetoxifySh::Client.new(model: "textdetox")

detoxify.analyze("Ты замечательный человек") # scored by textdetox
detoxify.analyze(comment, model: "original") # this call only; analyze_segments takes it too
```

`textdetox` reads many languages and returns only `toxicity`. The other five scores are then
`nil`, and `result.scores.to_h` leaves them out:

```ruby
result = detoxify.analyze(comment)

result.model # "textdetox"
result.scores.toxicity # 0.0012
result.scores.insult # nil
result.scores.to_h # { toxicity: 0.0012 }
```

- **It needs a paid plan.** Without one the call raises a `PermissionDeniedError` with the code
  `model_not_allowed`; its `help_url` is where to subscribe.
- **It costs more units** for each request than the default model.
- **Its longest text is 1,500 characters** (`DetoxifySh::MAX_TEXT_LENGTHS`). The client splits a
  longer one as it does for the default model: see Long texts.

`unbiased` is English, like the default, and fairer to text that names an identity (a
religion, a race, a sexuality). It returns the six scores and a seventh,
`result.scores.sexual_explicit`, which no other model has (so it is `nil` from them). It needs
no paid plan and costs the same units, and takes up to 2,000 characters in one request.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

A name is sent as it is given, so a model newer than this gem works too. Its texts are split at
the default model's limit, and its scores are `toxicity` and whichever of the others it returns.
Results are cached for each model apart; no model named and `original` named are the same
model.

## Long texts

The API takes up to 12,000 characters in one request (`DetoxifySh::MAX_TEXT_LENGTH`), or fewer
for another model (`DetoxifySh::MAX_TEXT_LENGTHS`). It counts
them as UTF-16 code units, so a character outside the Basic Multilingual Plane, such as most
emoji, counts as two, where Ruby's `String#length` counts it as one. A longer text is sent as
several requests, one after another, each cut after a sentence where one ends in reach, otherwise
after a word.

- `analyze(text)` returns one result: for each score the model returns, the highest among the
  segments. A text is as toxic as its worst part.
- `analyze_segments(text)` returns an Array with one result for each segment, in order. It is
  always an Array, of one result for a text that fits in one request.

```ruby
results = detoxify.analyze_segments(long_text)

results.each_with_index { |result, index| puts "#{index} #{result.scores.toxicity}" }
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is raised and the rest are not sent. With `split_long_texts: false` a long text
is sent whole and the API refuses it with an `InvalidRequestError`.

## Asynchronous calls and webhooks

`analyze` waits for the scores. `submit` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `analyze` costs, once scored.

```ruby
submission = detoxify.submit("You are a wonderful person", environment: "production")
submission.id
```

`environment` is one of your account's environments; `model:` can be named too. Nothing is read
from or kept in the cache. `submit` sends the text whole, so one longer than the model takes is
refused by the API. For those, `submit_large` cuts the text as `analyze` does and returns an
Array, one submission for each segment, each with its own id and its own delivery. If a segment
is refused its error is raised and the rest are not sent; the ones already taken stay taken.

### Fetching a result

```ruby
result = detoxify.get_result(submission.id)

if result.completed?
  puts result.result.scores.toxicity
elsif result.failed?
  puts result.error.code
end
# Otherwise it is pending: not scored yet. `result.status` says which, as a String.
```

A result is kept for three days after your last call for it. After that, or for an id that is
not yours, `get_result` raises a `DetoxifySh::DetoxifyError` whose `code` is `not_found`.
Fetching is free.

With no webhook to receive it (a script, a test), wait for it:

```ruby
result = detoxify.wait_for_result(submission.id, timeout: 30)
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is completed or failed. If the waits would pass `timeout` (60 seconds unless
you say) it raises a `DetoxifySh::DetoxifyError` whose `code` is `wait_timeout`; the result may
still come.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `DetoxifySh.verify_webhook` checks the signature and the delivery's age,
and returns what it says. Give it the body exactly as it arrived, before any JSON parsing. In
Rails:

```ruby
class DetoxifyWebhooksController < ActionController::API
  def create
    event = DetoxifySh.verify_webhook(
      ENV.fetch("DETOXIFY_WEBHOOK_SECRET"), request.headers, request.raw_post
    )
  rescue DetoxifySh::DetoxifyError => e
    raise unless e.code == "invalid_webhook"

    head :bad_request
  else
    # Answer within 10 seconds; do the work afterwards, in a job.
    DetoxifyEventJob.perform_later(event.id, event.type, event.result_id)
    head :no_content
  end
end
```

The event has what the job needs beside those: on `analysis.completed`,
`event.result.scores.toxicity`; on `analysis.failed`, `event.error.code`.

The headers can be a Hash with names in any case, a Rack environment (`request.env`), or
anything that answers `[]` with a header by its name, as Rails' `request.headers` does. In
Sinatra or plain Rack the body is `request.body.read`.

`event.id` is the same on every retry of a delivery, so drop one you have already handled.
`event.result_id` is the id `submit` answered with. It never carries the text. To find the text
without keeping the ids you were given, compute the id from the text:

```ruby
id = DetoxifySh.result_id(text) # or DetoxifySh.result_id(text, "unbiased")
```

`DetoxifySh.result_id` and `DetoxifySh.verify_webhook` need no client and no key.

## Errors

Everything the client raises is a `DetoxifySh::DetoxifyError` (also `DetoxifySh::Error`), with:

- `code`: the API's stable error code (`invalid_configuration` for a setup the client refuses);
- `status`: the HTTP status, or `nil` if nothing was sent or no answer arrived;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `help_url`: where to subscribe, pay or sign up;
- `retry_after`: seconds, if the API said.

Rescue a subclass to handle one kind of problem:

| Class                     | When                                                                                                                                        |
| ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| `InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                                     |
| `AuthenticationError`     | The key was not accepted, or a publishable key has expired.                                                                                 |
| `PermissionDeniedError`   | A publishable key used where it is not locked to, or a model or an asynchronous call the plan lacks (`model_not_allowed`, `plan_required`). |
| `QuotaExceededError`      | The month, the anonymous day or a publishable key's units are used up.                                                                      |
| `AccountSuspendedError`   | Unpaid usage must be paid first. See `help_url`.                                                                                            |
| `RateLimitError`          | Too many requests in a short time.                                                                                                          |
| `ServiceUnavailableError` | The service could not answer right now.                                                                                                     |
| `NetworkError`            | The API could not be reached, or did not answer in time.                                                                                    |

```ruby
begin
  detoxify.analyze(text)
rescue DetoxifySh::QuotaExceededError => e
  puts "More at #{e.help_url}"
end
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
`max_age: nil` keeps results until they are pushed out. Errors are never kept.

The cache belongs to the client and is safe to share between threads, so keep one client and
reuse it. A request's text can be up to 12,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it off with `cache: false` (or `nil`, or `max_size: 0`).

### A shared cache: Redis, PostgreSQL, MariaDB and others

Memory is per process. To share results between processes or servers, give `cache` a store.
The client then keeps results there, in place of memory. You pass a connection you already
have; this gem depends on no driver.

```ruby
require "detoxify_sh"
require "redis"

redis = Redis.new(url: ENV["REDIS_URL"], timeout: 0.25)
detoxify = DetoxifySh::Client.new(cache: DetoxifySh::RedisStore.new(redis))
```

`RedisStore` takes a `redis` gem client, a `redis-client` one, or a pool of either (a
`ConnectionPool`, or anything else with `with`), so it works with Redis, Valkey, KeyDB and
Dragonfly.

```ruby
require "pg"

database = PG.connect(ENV["DATABASE_URL"])
cache = DetoxifySh::SqlStore.new(database, dialect: :postgres) # or :mysql (MariaDB too), :sqlite

cache.create_table # once; or put cache.statements.create_table in a migration
detoxify = DetoxifySh::Client.new(cache: cache)
```

`SqlStore` takes a `pg` connection, a `mysql2` client or a `sqlite3` database, or a pool of
them. It uses one table, `detoxify_cache` (`table:` names another), and never creates it
unasked. Rows past their time are never read; call `cache.purge_expired` from a scheduled job to
delete them.

It also takes anything you can `call` with a block that is handed a connection, which is how to
use the connections Sequel or Active Record already hold:

```ruby
# Sequel
cache = DetoxifySh::SqlStore.new(DB.method(:synchronize), dialect: :postgres)

# Active Record
pool = ActiveRecord::Base.connection_pool
lend = ->(&use) { pool.with_connection { |connection| use.call(connection.raw_connection) } }
cache = DetoxifySh::SqlStore.new(lend, dialect: :postgres)
```

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model and the text. A call that names no model and one that names `original` share a
  key. The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store.
- **A result is kept six hours** from when it was fetched. `ttl_seconds:` on either store
  changes that.

A store never fails a call. If a read raises, or takes longer than `cache_timeout` (0.25
seconds by default), the client calls the API; if a write does, the result is not kept. Pass
`on_cache_error` to hear of it:

```ruby
DetoxifySh::Client.new(
  cache: DetoxifySh::RedisStore.new(redis),
  cache_timeout: 0.1,
  on_cache_error: ->(error, operation) { warn "detoxify cache #{operation}: #{error.message}" }
)
```

How the time limit works, because Ruby cannot safely stop a call that is waiting on a driver:

- **The store is called on a thread of the client's own**, and the client stops waiting for it
  at the limit. The late call is left to finish; it is never interrupted, which could leave a
  connection half-read. So a store must not depend on the thread it is called from (the Active
  Record example above takes its connection inside the call for that reason).
- **While a late call has not finished, the client skips the store**: reads are misses and
  writes are dropped at once, each reported to `on_cache_error`. A store that hangs costs a
  call the limit once, not every time, and is used again as soon as it answers.
- **Give your driver a timeout of its own too** (`timeout:` for `redis`, `connect_timeout` and
  `statement_timeout` for PostgreSQL, `read_timeout:` for `mysql2`). It is what ends a call
  that hangs and frees its connection.
- `cache_timeout: nil` calls the store on your own thread with no limit but the driver's.

One connection is used by one call at a time; with a pool, calls from different threads each
take their own.

Anything else is two methods:

```ruby
class MemcachedStore
  def initialize(dalli) = @dalli = dalli

  def get(key) = @dalli.get(key) # a String, or nil

  def set(key, value, ttl_seconds) = @dalli.set(key, value, ttl_seconds)
end

detoxify = DetoxifySh::Client.new(cache: MemcachedStore.new(Dalli::Client.new))
```

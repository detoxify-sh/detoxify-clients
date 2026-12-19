# detoxify-sh

The Rust client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from
one call. It is async on Tokio (Axum, Actix and the rest), with a blocking client behind a
feature, and needs Rust 1.85 or later.

```toml
[dependencies]
detoxify-sh = "2.1.0"
```

```rust
use detoxify_sh::Detoxify;

let detoxify = Detoxify::from_env(); // reads DETOXIFY_API_KEY
let result = detoxify.analyze("You are a wonderful person").await?;

if result.scores.toxicity > 0.8 {
    // hold the comment for review
}
```

`result.scores` has six probabilities from 0 to 1: `toxicity`, `severe_toxicity`, `obscene`,
`threat`, `insult` and `identity_attack`. Your application chooses the thresholds. `toxicity` is
an `f64`; the other five are `Option<f64>`, and are `Some` with the default model (see
[Models](#models)).

Build one client and share it: cloning is cheap, and clones share one connection pool and one
cache. In Axum, put it in your application's state.

## Configuration

```rust
use std::time::Duration;
use detoxify_sh::{CacheOptions, Detoxify};

let detoxify = Detoxify::builder()
    .api_key("dtx_…") // default: the DETOXIFY_API_KEY environment variable
    .base_url("https://api.detoxify.sh") // the default
    .timeout(Duration::from_secs(30)) // per attempt
    .max_retries(2)
    .cache(CacheOptions::default()) // 1,000 results for six hours; CacheOptions::disabled() turns it off
    .split_long_texts(true) // the default; see Long texts
    .model("textdetox") // default: none, the API's default model; see Models
    .build()?;
```

Without `api_key`, the key is read from `DETOXIFY_API_KEY` when the client is built.
`.no_api_key()` calls without one even if the variable is set. Without a key, calls are anonymous
and limited to a few a day. Get an API key from the [console](https://console.detoxify.sh/keys/),
and keep it on your server. In an app on someone's device, use a publishable key instead: see the
next section.

`build()` returns a `BuildError` for a base URL that is not http(s), a key that cannot be sent
in a header, or settings that do not fit the mode. `Detoxify::from_env()` (or `Detoxify::new()`)
panics on those instead.

No key ever appears in the client's `Debug` output or in any error.

## In an app on a device

Your API key must never be in an app that runs on someone else's machine (a desktop or mobile
app, a command-line tool you ship, a web page), where anyone can read it. Your server mints a
short-lived **publishable key** with it, and the app calls the API directly with that. What the
publishable key uses counts against your account exactly as your own calls do.

On your server:

```rust
use detoxify_sh::{Detoxify, PublishableKeyParams};

let detoxify = Detoxify::from_env(); // reads DETOXIFY_API_KEY

// In a route only your signed-in users can reach:
let minted = detoxify
    .create_publishable_key(PublishableKeyParams {
        expires_in: Some(600), // seconds; default 3600, at most 86400
        allowed_origins: Some(vec!["https://app.example.com".into()]), // for a web page of yours
        max_units: Some(200), // the most it may use
        label: Some(session.id.clone()), // shown beside its usage in the console; no personal data
        ..Default::default()
    })
    .await?;

Ok(minted.key) // send this to the app
```

In the app:

```rust
use detoxify_sh::Detoxify;

let detoxify = Detoxify::builder()
    .publishable_key_fn(|| async {
        // Any async function that returns the key, or an error of your own.
        reqwest::get("https://app.example.com/detoxify-key").await?.text().await
    })
    .build()?;

let result = detoxify.analyze(comment).await?;
```

Given a function, the client fetches a key when it first needs one and again when the API says
the key has expired, then repeats the request. Calls in flight together share one fetch. An error
the function returns is the call's error, `Error::Callback`, holding yours unchanged. With
`.publishable_key("dtxp_…")` alone, an expired key is an `Error::Authentication`
(`publishable_key_expired`).

A client given a publishable key, a function that fetches one or a device key is in client mode
without being told; `.mode(Mode::Server)` or `.mode(Mode::Client)` is there to say otherwise.

In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it, and it cannot mint. In
server mode it refuses a publishable key the same way. A refusal is found before anything is
sent: `build()` returns `BuildError::InvalidConfiguration`, and a call returns `Error::Api` with
the code `invalid_configuration` and no status (`Error::from` turns the first into the second).

What each lock does:

- `expires_in` always applies. Keep it short and let the client fetch a new key.
- `allowed_origins` stops other websites using the key: browsers say which page is calling and a
  page cannot change that. A program can claim any origin, so it does not stop a determined
  copier; the expiry and `max_units` limit what one gets.
- `max_units` caps what one key can use.
- `device_key` locks the key to one device, and does stop a copier.

### Device keys

The device holds a P-256 key pair, best in its keystore (the Secure Enclave, Android Keystore, a
TPM), where the private key cannot be read out. The app sends the key's thumbprint to your
server, which mints the publishable key with `device_key: Some(thumbprint)`. Each request is
then signed with the private key (a `DPoP` header), so a copy of the publishable key is useless
anywhere else.

This crate builds and encodes the proof and leaves the one signature to you, so it needs no
cryptography of its own. You give it the public key and a function that signs: ECDSA with
SHA-256 over the bytes it is given, answered as `r` then `s`, 32 bytes each (not DER). With the
`p256` crate (`features = ["ecdsa"]`):

```rust
use detoxify_sh::{Detoxify, DeviceKey};
use p256::ecdsa::signature::Signer;
use p256::ecdsa::{Signature, SigningKey};

let signing = SigningKey::from_slice(&stored_private_key)?; // or the keystore's own handle
let public = signing.verifying_key().to_encoded_point(false); // 0x04, then x, then y

let device = DeviceKey::from_sec1_bytes(public.as_bytes(), move |message| {
    let signature: Signature = signing.sign(message);

    Ok::<[u8; 64], std::convert::Infallible>(signature.to_bytes().into())
})
.expect("an uncompressed P-256 point");

// Your server passes this as device_key when it mints the key.
let key = key_from_my_server(device.thumbprint()).await?;

let detoxify = Detoxify::builder()
    .publishable_key(key)
    .device_key(device)
    .build()?;
```

`DeviceKey::new(x, y, sign)` takes the two coordinates as `[u8; 32]` instead. An error the
signing function returns is the call's error, `Error::Callback`.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

## Models

The API scores with its default model, `original`, unless you name another. Name one for every
call of a client, or for one call, which wins over the client's:

```rust
use detoxify_sh::{AnalyzeOptions, Detoxify};

let detoxify = Detoxify::builder().model("textdetox").build()?;
let result = detoxify.analyze("Ты замечательный человек").await?;

// Or for this call alone, on any client:
let result = detoxify
    .analyze_with("Ты замечательный человек", AnalyzeOptions::new().model("textdetox"))
    .await?;

println!("{}", result.scores.toxicity);
if let Some(insult) = result.scores.insult {
    // Only a model that returns this score gets here; textdetox does not.
    println!("{insult}");
}
```

`analyze_segments_with` does the same for `analyze_segments`.

`textdetox` reads many languages and returns only `toxicity`: the other five scores are `None`.
It needs a paid plan, without which a call fails with an `Error::PermissionDenied` whose code is
`model_not_allowed`, and a request to it costs more units. Its longest text is 1,500 characters;
the client splits a longer one (see the next section).

`unbiased` is English, like the default, and fairer to text that names an identity (a
religion, a race, a sexuality). It returns the six scores and a seventh,
`scores.sexual_explicit`, which no other model has and is `None` from any other. It needs no
paid plan and costs the same units, and its longest text is 2,000 characters.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

The name is sent as given, so a model newer than this client works too. Its result has
`toxicity` and whichever of the other scores it returns.

## Long texts

One request takes a text of up to 12,000 characters (`detoxify_sh::MAX_TEXT_LENGTH`), or as many
as the model named takes (`detoxify_sh::MAX_TEXT_LENGTHS`: 1,500 for `textdetox`, 2,000 for
`unbiased`). They are counted as the API counts them, in UTF-16 code units: a `char` above
U+FFFF (most emoji) counts 2 and any other 1, so it is not the text's `len()`, which is in
bytes. A longer text is sent in segments, each cut after a sentence where one ends in reach,
otherwise after a word, and never inside a `char`.

- `analyze(text)` returns one result: for each score the model has, the highest among the
  segments. A text is as toxic as its worst part.
- `analyze_segments(text)` returns a `Vec` with one result for each segment, in order. It is
  always a `Vec`, of one result for a text that fits in one request.

```rust
let results = detoxify.analyze_segments(long_text).await?;

for (index, result) in results.iter().enumerate() {
    println!("{index} {}", result.scores.toxicity);
}
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is returned and the rest are not sent. With `.split_long_texts(false)` a long
text is sent whole and the API refuses it with an `Error::InvalidRequest`.

## Asynchronous calls and webhooks

`analyze` waits for the scores. `submit` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `analyze` costs, once scored.

```rust
let submission = detoxify
    .submit("You are a wonderful person", "production")
    .await?;

println!("{}", submission.id);
```

The environment is one of your account's environments; `submit_with` names a model too
(`AnalyzeOptions::new().model("unbiased")`). Nothing is read from or kept in the cache. `submit`
sends the text whole, so one longer than the model takes is refused by the API. For those,
`submit_large` cuts the text as `analyze` does and returns a `Vec<Submission>`, one submission
for each segment, each with its own id and its own delivery. If a segment is refused its error
is returned and the rest are not sent; the ones already taken stay taken.

### Fetching a result

```rust
use detoxify_sh::AsyncResult;

match detoxify.get_result(&submission.id).await? {
    AsyncResult::Completed { result, .. } => println!("{}", result.scores.toxicity),
    AsyncResult::Failed { error, .. } => println!("{}", error.code),
    AsyncResult::Pending { .. } => println!("not scored yet"),
}
```

A failed result is returned in `Ok`, not as an `Err`. A result is kept for three days after
your last call for it. After that, or for an id that is not yours, `get_result` returns an
`Error::Api` whose `code()` is `not_found`. Fetching is free.

With no webhook to receive it (a script, a test), wait for it:

```rust
use std::time::Duration;

let result = detoxify
    .wait_for_result_with(&submission.id, Duration::from_secs(30))
    .await?;
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is completed or failed. If the waits would pass the limit (60 seconds with
`wait_for_result`) it returns an `Error::Api` whose `code()` is `wait_timeout`; the result may
still come. Dropping the future stops the wait.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `verify_webhook` checks the signature and the delivery's age, and returns
what it says. Give it the body exactly as it arrived, before any JSON parsing. With axum:

```rust
use axum::body::Bytes;
use axum::http::{HeaderMap, StatusCode};
use detoxify_sh::verify_webhook;

// Router::new().route("/webhooks/detoxify", post(detoxify_webhook))
async fn detoxify_webhook(headers: HeaderMap, body: Bytes) -> StatusCode {
    let secret = std::env::var("DETOXIFY_WEBHOOK_SECRET").expect("the webhook's secret");
    let event = match verify_webhook(&secret, &headers, &body) {
        Ok(event) => event,
        Err(error) if error.code() == Some("invalid_webhook") => return StatusCode::BAD_REQUEST,
        Err(_) => return StatusCode::INTERNAL_SERVER_ERROR,
    };

    // Answer within 10 seconds; do the work afterwards.
    tokio::spawn(async move {
        match (event.event_type.as_str(), &event.result, &event.error) {
            ("analysis.completed", Some(result), _) => {
                println!("{} {}", event.result_id, result.scores.toxicity)
            }
            ("analysis.failed", _, Some(error)) => println!("{} {}", event.result_id, error.code),
            _ => {}
        }
    });

    StatusCode::NO_CONTENT
}
```

The headers are any pairs of name and value: an `http::HeaderMap` by reference, as here, or a
map or list of strings. The body is bytes or a string. `verify_webhook_with` takes a tolerance
of your own in place of five minutes (`WebhookOptions::new().tolerance(…)`).

`event.id` is the same on every retry of a delivery, so drop one you have already handled.
`event.result_id` is the id `submit` answered with. It never carries the text. To find the text
without keeping the ids you were given, compute the id from the text:

```rust
use detoxify_sh::result_id;

let id = result_id(text, None); // or result_id(text, Some("unbiased"))
```

`result_id` and `verify_webhook` are plain functions: they need no client, no key and no
async runtime.

## Errors

`analyze` returns `Result<AnalyzeResult, detoxify_sh::Error>` (and `analyze_segments` a
`Result<Vec<AnalyzeResult>, detoxify_sh::Error>`). Match a variant to handle one kind
of problem:

| Variant                     | When                                                                                                                                                           |
| --------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Error::InvalidRequest`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                                                        |
| `Error::Authentication`     | The key was not accepted, or a publishable key has expired.                                                                                                    |
| `Error::PermissionDenied`   | A publishable key used from an origin or device it is not locked to, or a model or an asynchronous call the plan lacks (`model_not_allowed`, `plan_required`). |
| `Error::QuotaExceeded`      | The month, the anonymous day or a publishable key's units are used up.                                                                                         |
| `Error::AccountSuspended`   | Unpaid usage must be paid first. See `help_url`.                                                                                                               |
| `Error::RateLimit`          | Too many requests in a short time.                                                                                                                             |
| `Error::ServiceUnavailable` | The service could not answer right now.                                                                                                                        |
| `Error::Network`            | The API could not be reached, or did not answer in time.                                                                                                       |
| `Error::Callback`           | Your own key function or device key signer returned an error.                                                                                                  |
| `Error::Api`                | Anything else, including codes newer than this client.                                                                                                         |

Every variant but `Network` and `Callback` holds an `ApiError`. The `Error` itself answers:

- `code()`: the API's stable error code (`None` for a network error or one of your own);
- `status()`: the HTTP status (`None` when no response arrived);
- `message()`: for people, and it may change;
- `details()`: per-field problems, on `invalid_request`;
- `help_url()`: where to subscribe, pay or sign up;
- `retry_after()`: a `Duration`, if the API said.

```rust
use detoxify_sh::Error;

match detoxify.analyze(text).await {
    Ok(result) => println!("{}", result.scores.toxicity),
    Err(Error::QuotaExceeded(error)) => {
        println!("More at {}", error.help_url().unwrap_or_default())
    }
    Err(error) => return Err(error.into()),
}
```

An answer that is not the API's (a proxy's error page, say) is `Error::Api` with the code
`unexpected_response`, and a client used in a way its mode refuses is `Error::Api` with the code
`invalid_configuration`. So are a result that is not there (`not_found`), one still pending when
`wait_for_result` gave up (`wait_timeout`) and a webhook delivery that is not genuine
(`invalid_webhook`). `Error` is `#[non_exhaustive]`, so a match needs a catch-all arm.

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
used go first), each for `max_age` after it was fetched, however often it is read. `max_age: None`
keeps results until they are pushed out. Errors are never kept, and two calls for the same text
at the same moment both reach the API. A model's result for a text is kept apart from another
model's and from no model's.

The cache belongs to the client and its clones, so keep one client and reuse it. A request's text can
be up to 12,000 characters, so at the default size the cache holds a few tens of megabytes at
most. Turn it off with `.cache(CacheOptions::disabled())`.

### A shared cache: Redis, PostgreSQL, MariaDB and others

Memory is per process. To share results between processes or servers, give `cache` a store.
The client then keeps results there, in place of memory. You pass a connection you already
have. Without the features below, this crate depends on no driver.

For Redis, turn on the `redis-1` feature (`cargo add detoxify-sh --features redis-1`):

```rust
use detoxify_sh::Detoxify;
use detoxify_sh::cache::RedisStore;

let redis = redis::Client::open(std::env::var("REDIS_URL")?)?;
let connection = redis::aio::ConnectionManager::new(redis).await?;
let detoxify = Detoxify::builder()
    .cache(RedisStore::new(connection))
    .build()?;
```

`RedisStore` takes any async connection of the `redis` crate (1.x): a `ConnectionManager`, a
`MultiplexedConnection`, a cluster connection. So it works with Redis, Valkey, KeyDB and
Dragonfly.

For a database, turn on the `sqlx-0_8` feature (`cargo add detoxify-sh --features sqlx-0_8`):

```rust
use detoxify_sh::Detoxify;
use detoxify_sh::cache::{SqlDialect, SqlStore};

let pool = sqlx::PgPool::connect(&std::env::var("DATABASE_URL")?).await?;
let cache = SqlStore::new(pool, SqlDialect::Postgres); // or MySql (MariaDB too), Sqlite

cache.create_table().await?; // once; or put cache.statements().create_table in a migration
let detoxify = Detoxify::builder().cache(cache.clone()).build()?;
```

`SqlStore` takes a pool of the `sqlx` crate (0.8): a `PgPool`, a `MySqlPool` or a
`SqlitePool`. The feature turns on none of `sqlx`'s drivers; your own `sqlx` dependency names
the database. The store uses one table, `detoxify_cache` (`.table("name")?` names another),
and never creates it unasked. Rows past their time are never read; call
`cache.purge_expired().await` from a scheduled job to delete them.

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model and the text. A request that names no model has the key of one that names
  `original`. The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store.
- **A result is kept six hours** from when it was fetched. `.ttl_seconds(n)` on either store
  changes that.

A store never fails a call. If a read fails, or takes longer than `cache_timeout` (default
250 ms), the client calls the API; if a write does, the result is not kept. Pass
`on_cache_error` to hear of it:

```rust
use std::time::Duration;

let detoxify = Detoxify::builder()
    .cache(RedisStore::new(connection))
    .cache_timeout(Duration::from_millis(100))
    .on_cache_error(|error, operation| eprintln!("detoxify cache {operation}: {error}"))
    .build()?;
```

Anything else is a `CacheStore`: two functions, each returning a boxed future.

```rust
use detoxify_sh::{CacheFuture, CacheStore};

struct Memcached(memcache_client::Client);

impl CacheStore for Memcached {
    fn get<'a>(&'a self, key: &'a str) -> CacheFuture<'a, Option<String>> {
        Box::pin(async move { Ok(self.0.get(key).await?) }) // a string, or None
    }

    fn set<'a>(&'a self, key: &'a str, value: &'a str, ttl_seconds: u64) -> CacheFuture<'a, ()> {
        Box::pin(async move { Ok(self.0.set(key, value, ttl_seconds).await?) })
    }
}

let detoxify = Detoxify::builder().cache(Memcached(client)).build()?;
```

The same goes for another Redis or SQL driver, or another version of `redis` or `sqlx`:
`RedisStore` and `SqlStore` work through two small traits, `cache::RedisConnection` (`get`
and `set_ex`) and `cache::SqlExecutor` (one `run`). Implement one on a type of your own that
wraps your connection, and no feature is needed.

The blocking client takes a store too. It runs the store's futures on the calling thread, and
the time limit ends a wait, not code that blocks the thread: give a store that blocks its
driver's own timeout.

## Blocking

For code without an async runtime, turn on the `blocking` feature:

```toml
[dependencies]
detoxify-sh = { version = "2.1.0", features = ["blocking"] }
```

```rust
let detoxify = detoxify_sh::blocking::Detoxify::from_env();
let result = detoxify.analyze("You are a wonderful person")?;
```

It takes the same builder settings, has the same methods and behaves the same way; its
`publishable_key_fn` takes a plain function, `Fn() -> Result<String, E>`. Like
`reqwest::blocking`, which it uses, it must not be created or used inside an async runtime.

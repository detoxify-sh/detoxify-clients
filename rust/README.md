# detoxify-sh

The Rust client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from
one call. It is async on Tokio (Axum, Actix and the rest), with a blocking client behind a
feature, and needs Rust 1.85 or later.

```toml
[dependencies]
detoxify-sh = "1.0.4"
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
`threat`, `insult` and `identity_attack`. Your application chooses the thresholds.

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
    .build()?;
```

Without `api_key`, the key is read from `DETOXIFY_API_KEY` when the client is built.
`.no_api_key()` calls without one even if the variable is set. Without a key, calls are anonymous
and limited to a few a day. Get an API key from the [console](https://console.detoxify.sh/keys/),
and keep it on your server.

`build()` returns a `BuildError` for a base URL that is not http(s) or a key that cannot be sent
in a header. `Detoxify::from_env()` (or `Detoxify::new()`) panics on those instead.

The key never appears in the client's `Debug` output or in any error.

## Long texts

One request takes a text of up to 20,000 characters (`detoxify_sh::MAX_TEXT_LENGTH`). They are
counted as the API counts them, in UTF-16 code units: a `char` above U+FFFF (most emoji) counts
2 and any other 1, so it is not the text's `len()`, which is in bytes. A longer text is sent in
segments, each cut after a sentence where one ends in reach, otherwise after a word, and never
inside a `char`.

- `analyze(text)` returns one result: for each score, the highest among the segments. A text is as
  toxic as its worst part.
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

## Errors

`analyze` returns `Result<AnalyzeResult, detoxify_sh::Error>` (and `analyze_segments` a
`Result<Vec<AnalyzeResult>, detoxify_sh::Error>`). Match a variant to handle one kind
of problem:

| Variant                     | When                                                                     |
| --------------------------- | ------------------------------------------------------------------------ |
| `Error::InvalidRequest`     | The text is empty or too long (`invalid_request`, `payload_too_large`).  |
| `Error::Authentication`     | The API key was not accepted.                                            |
| `Error::QuotaExceeded`      | The free plan's month, or the anonymous day, is used up. See `help_url`. |
| `Error::AccountSuspended`   | Unpaid usage must be paid first. See `help_url`.                         |
| `Error::RateLimit`          | Too many requests in a short time.                                       |
| `Error::ServiceUnavailable` | The service could not answer right now.                                  |
| `Error::Network`            | The API could not be reached, or did not answer in time.                 |
| `Error::Api`                | Anything else, including codes newer than this client.                   |

Every variant but `Network` holds an `ApiError`. The `Error` itself answers:

- `code()`: the API's stable error code (`None` for a network error);
- `status()`: the HTTP status;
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
`unexpected_response`. `Error` is `#[non_exhaustive]`, so a match needs a catch-all arm.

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
at the same moment both reach the API.

The cache belongs to the client and its clones, so keep one client and reuse it. A request's text can
be up to 20,000 characters, so at the default size the cache holds a few tens of megabytes at
most. Turn it off with `.cache(CacheOptions::disabled())`.

## Blocking

For code without an async runtime, turn on the `blocking` feature:

```toml
[dependencies]
detoxify-sh = { version = "1.0.4", features = ["blocking"] }
```

```rust
let detoxify = detoxify_sh::blocking::Detoxify::from_env();
let result = detoxify.analyze("You are a wonderful person")?;
```

It takes the same builder settings, has the same two methods and behaves the same way. Like
`reqwest::blocking`, which it uses, it must not be created or used inside an async runtime.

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

`result.scores` has six probabilities from 0 to 1: `toxicity`, `severe_toxicity`, `obscene`,
`threat`, `insult` and `identity_attack`. Your application chooses the thresholds.

## Configuration

```ruby
DetoxifySh::Client.new(
  api_key: "dtx_…", # default: ENV["DETOXIFY_API_KEY"]; nil calls without a key
  base_url: "https://api.detoxify.sh", # the default
  timeout: 30, # seconds, per attempt
  max_retries: 2,
  cache: { max_size: 1000, max_age: 6 * 60 * 60 } # the default; false turns it off
)
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. A client holds no connection between calls and is safe to
share between threads.

## Errors

Everything the client raises is a `DetoxifySh::DetoxifyError` (also `DetoxifySh::Error`), with:

- `code`: the API's stable error code;
- `status`: the HTTP status;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `help_url`: where to subscribe, pay or sign up;
- `retry_after`: seconds, if the API said.

Rescue a subclass to handle one kind of problem:

| Class                     | When                                                                     |
| ------------------------- | ------------------------------------------------------------------------ |
| `InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`).  |
| `AuthenticationError`     | The API key was not accepted.                                            |
| `QuotaExceededError`      | The free plan's month, or the anonymous day, is used up. See `help_url`. |
| `AccountSuspendedError`   | Unpaid usage must be paid first. See `help_url`.                         |
| `RateLimitError`          | Too many requests in a short time.                                       |
| `ServiceUnavailableError` | The service could not answer right now.                                  |
| `NetworkError`            | The API could not be reached, or did not answer in time.                 |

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
reuse it. Texts can be up to 10,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it off with `cache: false` (or `nil`, or `max_size: 0`).

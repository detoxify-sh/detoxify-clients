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
  cache: { max_size: 1000, max_age: 6 * 60 * 60 }, # the default; false turns it off
  split_long_texts: true # the default; see Long texts
)
```

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. A client holds no connection between calls and is safe to
share between threads.

## Long texts

The API takes up to 20,000 characters in one request (`DetoxifySh::MAX_TEXT_LENGTH`). It counts
them as UTF-16 code units, so a character outside the Basic Multilingual Plane, such as most
emoji, counts as two, where Ruby's `String#length` counts it as one. A longer text is sent as
several requests, one after another, each cut after a sentence where one ends in reach, otherwise
after a word.

- `analyze(text)` returns one result: for each score, the highest among the segments. A text is as
  toxic as its worst part.
- `analyze_segments(text)` returns an Array with one result for each segment, in order. It is
  always an Array, of one result for a text that fits in one request.

```ruby
results = detoxify.analyze_segments(long_text)

results.each_with_index { |result, index| puts "#{index} #{result.scores.toxicity}" }
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is raised and the rest are not sent. With `split_long_texts: false` a long text
is sent whole and the API refuses it with an `InvalidRequestError`.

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
reuse it. A request's text can be up to 20,000 characters, so at the default size the cache holds a few tens of megabytes at most. Turn it off with `cache: false` (or `nil`, or `max_size: 0`).

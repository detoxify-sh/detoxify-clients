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
  mode: nil, # :server or :client; by default :client when given a publishable key
  api_key: "dtx_…", # default: ENV["DETOXIFY_API_KEY"]; nil calls without a key
  base_url: "https://api.detoxify.sh", # the default
  timeout: 30, # seconds, per attempt
  max_retries: 2,
  cache: { max_size: 1000, max_age: 6 * 60 * 60 }, # the default; false turns it off
  split_long_texts: true # the default; see Long texts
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

- `code`: the API's stable error code (`invalid_configuration` for a setup the client refuses);
- `status`: the HTTP status, or `nil` if nothing was sent or no answer arrived;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `help_url`: where to subscribe, pay or sign up;
- `retry_after`: seconds, if the API said.

Rescue a subclass to handle one kind of problem:

| Class                     | When                                                                    |
| ------------------------- | ----------------------------------------------------------------------- |
| `InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| `AuthenticationError`     | The key was not accepted, or a publishable key has expired.             |
| `PermissionDeniedError`   | A publishable key used from an origin or device it is not locked to.    |
| `QuotaExceededError`      | The month, the anonymous day or a publishable key's units are used up.  |
| `AccountSuspendedError`   | Unpaid usage must be paid first. See `help_url`.                        |
| `RateLimitError`          | Too many requests in a short time.                                      |
| `ServiceUnavailableError` | The service could not answer right now.                                 |
| `NetworkError`            | The API could not be reached, or did not answer in time.                |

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

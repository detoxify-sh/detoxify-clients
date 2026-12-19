# detoxify_sh

The Elixir client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text, from
one call. Elixir 1.17 and later; it uses [Req](https://hex.pm/packages/req), which Phoenix
applications usually have already. It works from Erlang and Gleam too.

```elixir
# mix.exs
def deps do
  [
    {:detoxify_sh, "~> 0.1"}
  ]
end
```

```elixir
client = DetoxifySh.new() # reads DETOXIFY_API_KEY

{:ok, result} = DetoxifySh.analyze(client, "You are a wonderful person")

if result.scores.toxicity > 0.8 do
  # hold the comment for review
end
```

`result.scores` is a `%DetoxifySh.Scores{}` with six probabilities from 0 to 1: `toxicity`,
`severe_toxicity`, `obscene`, `threat`, `insult` and `identity_attack`. Your application
chooses the thresholds. `DetoxifySh.analyze!/2` returns the result and raises the error instead.
With a model other than the default, only `toxicity` is sure to be there: see
[Choosing a model](#choosing-a-model).

Calls are synchronous. To score text without holding up the caller, run them in a `Task`.

## In a Phoenix application

Keep the key in `config/runtime.exs`, where every client finds it:

```elixir
config :detoxify_sh, api_key: System.get_env("DETOXIFY_API_KEY")
```

A client is plain data, so make it where it is used:

```elixir
defmodule MyApp.Moderation do
  def review(comment) do
    case DetoxifySh.analyze(DetoxifySh.new(), comment.body) do
      {:ok, %{scores: %{toxicity: toxicity}}} when toxicity > 0.8 -> :hold
      {:ok, _result} -> :publish
      {:error, %DetoxifySh.QuotaExceededError{help_url: url}} -> {:hold, "more at #{url}"}
      {:error, _error} -> :hold
    end
  end
end
```

To use your application's own connection pool, pass it to Req:
`DetoxifySh.new(req_options: [finch: MyApp.Finch])`.

## Configuration

```elixir
DetoxifySh.new(
  api_key: "dtx_…", # default: config, then DETOXIFY_API_KEY; nil calls without a key
  publishable_key: nil, # client mode: a publishable key, or a function that fetches one
  mode: :server, # or :client; default: :client with a publishable_key, else :server
  base_url: "https://api.detoxify.sh", # the default
  timeout: 30_000, # milliseconds, per attempt
  max_retries: 2,
  model: nil, # the default: the API's default model; see Choosing a model
  cache: true, # the default: the application's cache; false turns it off; or a store
  split_long_texts: true # the default; see Long texts
)
```

Each option left out is read from `config :detoxify_sh, <option>: …` before its default, so
`config :detoxify_sh, base_url: "https://detoxify-proxy.example.com"` points every client at
another address, such as your own proxy.

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Keep the key on your server; for a browser or an app, mint
a publishable key instead: see the next section. Neither the client's inspected form nor any
error shows a key.

## For a browser or an app

Your API key must never be in a page or an app, where anyone can read it. Your server mints a
short-lived **publishable key** with it, and the page or app calls the API directly with that.
What the publishable key uses counts against your account exactly as your own calls do.

On your server, in a route only your signed-in users can reach:

```elixir
client = DetoxifySh.new() # reads DETOXIFY_API_KEY

{:ok, %DetoxifySh.PublishableKey{key: key}} =
  DetoxifySh.create_publishable_key(client,
    expires_in: 600, # seconds; default 3600, at most 86400
    allowed_origins: ["https://app.example.com"], # only pages of yours may use it
    max_units: 200, # the most it may use
    label: session.id # shown beside its usage in the console; no personal data
  )

send_resp(conn, 200, key)
```

The page or app then uses `key` with the client library for its own language, in client mode.
`create_publishable_key!/2` returns the key's struct and raises the error instead. The struct
also has `id`, `expires_at` (as the API wrote it) and the locks; its inspected form leaves out
`key`.

What each lock does:

- `expires_in` always applies. Keep it short and let the app fetch a new key.
- `allowed_origins` stops other websites using the key: browsers say which page is calling and a
  page cannot change that. A program can claim any origin, so it does not stop a determined
  copier; the expiry and `max_units` limit what one gets.
- `max_units` caps what one key can use.
- `device_key` locks the key to one device, and does stop a copier. The app makes a device key,
  sends your server its thumbprint, and signs each request with it; pass the thumbprint on:
  `create_publishable_key(client, device_key: thumbprint)`.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

### An Elixir program on someone's device

An Elixir program that runs where its user could read an API key (a Nerves device, a desktop or
command-line tool, a Livebook you hand out) is a client too. Give it a publishable key from your
server:

```elixir
defmodule MyApp.Backend do
  # Your own server's route that mints a key for this user.
  def detoxify_key do
    case Req.get("https://app.example.com/detoxify-key") do
      {:ok, %{status: 200, body: key}} -> {:ok, key}
      {:ok, response} -> {:error, {:detoxify_key, response.status}}
      {:error, exception} -> {:error, exception}
    end
  end
end

client = DetoxifySh.new(publishable_key: &MyApp.Backend.detoxify_key/0)

{:ok, result} = DetoxifySh.analyze(client, comment)
```

Given a function, the client fetches a key when it first needs one and again when the API says
the key has expired, then repeats the request. The function returns the key, `{:ok, key}` or
`{:error, reason}`; an `{:error, reason}` is what the call returns, and what it raises the call
raises. The key is kept by a process the `:detoxify_sh` application starts, for every client with
the same `base_url` and the same function, and calls made together share one fetch. So pass a
named function, as above, or one closure you keep: a new closure over new values on each call is
a different function, and fetches a key each time. Given a string, an expired key is a
`DetoxifySh.AuthenticationError` (`publishable_key_expired`).

A client given a publishable key is in client mode without being told; `mode` exists to say
otherwise. In client mode the client protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses an API key wherever one is given to it (a `DetoxifySh.Error` with
the code `"invalid_configuration"`, raised by `new/1` before anything is sent, or returned by
the call if the key function returned one), and it cannot mint. In server mode it refuses a
publishable key the same way. An `api_key` in `config :detoxify_sh` is refused in client mode
too; pass `api_key: nil` if the same application really does both.

This client does not sign requests with a device key, so it cannot use a publishable key locked
to a device, and refuses the `device_key` option.

## Choosing a model

The API has more than one model. With none named, a text is scored by the default model,
`original`, which returns six scores. Name another for every call of a client, or for one
call, which wins over the client's:

```elixir
client = DetoxifySh.new(model: "textdetox")

{:ok, result} = DetoxifySh.analyze(client, "Ты замечательный человек")

{:ok, result} = DetoxifySh.analyze(DetoxifySh.new(), comment, model: "textdetox")
```

`analyze_segments/3` and the `!` functions take the same option, and
`config :detoxify_sh, model: "textdetox"` sets it for every client.

`textdetox` reads many languages and returns only `toxicity`. A score a model does not return
is `nil`, so check for it before comparing: in Elixir `nil > 0.8` is true.

```elixir
if result.scores.toxicity > 0.8 or (result.scores.insult || 0.0) > 0.8 do
  # hold the comment for review
end
```

- It needs a paid plan. Without one the call returns a `DetoxifySh.PermissionDeniedError` with
  the code `model_not_allowed`, and `help_url` says where to get a plan.
- It costs more units for each request than the default model.
- Its longest text is 1,500 characters, and the client splits a longer one (see Long texts).
  `DetoxifySh.max_text_lengths/0` has each model's limit.

`unbiased` is English, like the default, and fairer to text that names an identity (a
religion, a race, a sexuality). It returns the six scores and a seventh,
`result.scores.sexual_explicit`, which no other model has: it is `nil` from any other. It needs
no paid plan and costs the same units, and takes up to 2,000 characters in one request.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

The client sends a model's name as it is given, so a model newer than this client can be named
too. Each model's results are cached apart from another's.

## Long texts

The API takes up to 12,000 characters in one request (`DetoxifySh.max_text_length/0`), or fewer
for a model that says so (`DetoxifySh.max_text_lengths/0`). They are
counted as the API counts them, in UTF-16 code units: a code point above U+FFFF, such as most
emoji, counts 2 and every other one counts 1, which is neither `String.length/1` nor
`byte_size/1`. A longer text is sent as several requests, one after another, each cut after a
sentence where one ends in reach, otherwise after a word.

- `analyze/2` returns one result: for each score, the highest among the segments. A text is as
  toxic as its worst part.
- `analyze_segments/2` returns `{:ok, results}`, a list with one result for each segment, in
  order. It is always a list, of one result for a text that fits in one request.
  `analyze_segments!/2` returns the list and raises the error instead.

```elixir
{:ok, results} = DetoxifySh.analyze_segments(client, long_text)

for {%{scores: scores}, index} <- Enum.with_index(results) do
  IO.puts("#{index} #{scores.toxicity}")
end
```

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is returned and the rest are not sent. With `split_long_texts: false` a long
text is sent whole and the API refuses it with a `DetoxifySh.InvalidRequestError`.

## Asynchronous calls and webhooks

`analyze/2` waits for the scores. `submit/3` does not: it hands the text over and returns at once
with the id its result will have. When the text has been scored, every webhook you gave that
environment in the console is sent the result. Asynchronous calls need a paid plan and your API
key (server mode), and cost what the same `analyze/2` costs, once scored.

```elixir
{:ok, %DetoxifySh.Submission{id: id}} =
  DetoxifySh.submit(client, "You are a wonderful person", "production")
```

The environment is one of your account's environments; `model:` can be named too. Nothing is read
from or kept in the cache. `submit/3` sends the text whole, so one longer than the model takes is
refused by the API. For those, `submit_large/3` cuts the text as `analyze/2` does and returns
`{:ok, submissions}`, a list with one submission for each segment, each with its own id and its
own delivery. If a segment is refused its error is returned and the rest are not sent; the ones
already taken stay taken.

### Fetching a result

```elixir
case DetoxifySh.get_result(client, id) do
  {:ok, %DetoxifySh.AsyncResult{status: :completed, result: result}} ->
    IO.puts(result.scores.toxicity)

  {:ok, %DetoxifySh.AsyncResult{status: :failed, error: error}} ->
    IO.puts(error.code)

  # Not scored yet.
  {:ok, %DetoxifySh.AsyncResult{status: :pending}} ->
    :ok

  {:error, error} ->
    raise error
end
```

A result is kept for three days after your last call for it. After that, or for an id that is
not yours, `get_result/2` returns a `DetoxifySh.Error` whose `code` is `"not_found"`. Fetching is
free.

With no webhook to receive it (a script, a test), wait for it:

```elixir
{:ok, result} = DetoxifySh.wait_for_result(client, id, timeout: 30_000)
```

It asks at once, then after half a second, doubling to five seconds between asks, and returns
the result once it is `:completed` or `:failed`. If the waits would pass `timeout` (in
milliseconds, 60,000 unless you say) it returns a `DetoxifySh.Error` whose `code` is
`"wait_timeout"`; the result may still come. The calling process sleeps between asks.

`submit!/3`, `submit_large!/3`, `get_result!/2` and `wait_for_result!/3` return the value and
raise the error instead.

### Receiving a webhook

Each delivery is signed with the webhook's secret (`whsec_…`, shown once in the console when
you add the webhook). `DetoxifySh.verify_webhook/3` checks the signature and the delivery's age,
and returns what it says. Give it the body exactly as it arrived, before any JSON parsing. In a
Phoenix application `Plug.Parsers` reads a JSON body before a controller runs, so receive
deliveries in a plug of your own, placed in the endpoint before `Plug.Parsers`:

```elixir
defmodule MyAppWeb.DetoxifyWebhook do
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(options), do: options

  @impl true
  def call(%Plug.Conn{method: "POST", request_path: "/webhooks/detoxify"} = conn, _options) do
    # A delivery is small: one read holds all of it.
    {:ok, body, conn} = read_body(conn)
    secret = System.fetch_env!("DETOXIFY_WEBHOOK_SECRET")

    case DetoxifySh.verify_webhook(secret, conn.req_headers, body) do
      {:ok, event} ->
        # Answer within 10 seconds; do the work afterwards.
        Task.Supervisor.start_child(MyApp.TaskSupervisor, fn -> handle(event) end)
        conn |> send_resp(204, "") |> halt()

      {:error, %DetoxifySh.Error{code: "invalid_webhook"}} ->
        conn |> send_resp(400, "") |> halt()

      {:error, error} ->
        raise error
    end
  end

  def call(conn, _options), do: conn

  defp handle(%DetoxifySh.WebhookEvent{type: "analysis.completed"} = event) do
    IO.puts("#{event.result_id} #{event.result.scores.toxicity}")
  end

  defp handle(%DetoxifySh.WebhookEvent{type: "analysis.failed"} = event) do
    IO.puts("#{event.result_id} #{event.error.code}")
  end

  defp handle(_event), do: :ok
end
```

```elixir
# lib/my_app_web/endpoint.ex
plug MyAppWeb.DetoxifyWebhook
plug Plug.Parsers, parsers: [:urlencoded, :multipart, :json], json_decoder: Jason
```

`event.id` is the same on every retry of a delivery, so drop one you have already handled.
`event.result_id` is the id `submit/3` answered with. It never carries the text. To find the text
without keeping the ids you were given, compute the id from the text:

```elixir
id = DetoxifySh.result_id(text) # or DetoxifySh.result_id(text, "unbiased")
```

`result_id/1` and `verify_webhook/3` need no client and no key. They are also
`DetoxifySh.Webhooks.result_id/1` and `DetoxifySh.Webhooks.verify/3`, and `verify_webhook!/3`
returns the event and raises the error.

## Errors

`analyze/2`, `analyze_segments/2` and `create_publishable_key/2` return `{:error, exception}`,
and `analyze!/2`, `analyze_segments!/2` and `create_publishable_key!/2` raise it. Every exception
has:

- `code`: the API's stable error code, or `"invalid_configuration"` for a client set up in a way
  it refuses, `"invalid_webhook"` for a webhook delivery that is not genuine, `"wait_timeout"`
  for a result still pending when the wait for it ran out;
- `status`: the HTTP status;
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `help_url`: where to subscribe, pay or sign up;
- `retry_after`: seconds, if the API said.

Match on the exception to handle one kind of problem:

| Exception                            | When                                                                                                                                      |
| ------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------- |
| `DetoxifySh.InvalidRequestError`     | The text is empty or too long (`invalid_request`, `payload_too_large`).                                                                   |
| `DetoxifySh.AuthenticationError`     | The key was not accepted, or a publishable key has expired.                                                                               |
| `DetoxifySh.PermissionDeniedError`   | A publishable key used where it is not allowed, or a model or an asynchronous call the plan lacks (`model_not_allowed`, `plan_required`). |
| `DetoxifySh.QuotaExceededError`      | The month, the anonymous day or a publishable key's units are used up.                                                                    |
| `DetoxifySh.AccountSuspendedError`   | Unpaid usage must be paid first. See `help_url`.                                                                                          |
| `DetoxifySh.RateLimitError`          | Too many requests in a short time.                                                                                                        |
| `DetoxifySh.ServiceUnavailableError` | The service could not answer right now.                                                                                                   |
| `DetoxifySh.NetworkError`            | The API could not be reached, or did not answer in time.                                                                                  |
| `DetoxifySh.Error`                   | Anything else, including codes newer than this client.                                                                                    |

```elixir
case DetoxifySh.analyze(client, text) do
  {:ok, result} -> result
  {:error, %DetoxifySh.QuotaExceededError{help_url: url}} -> IO.puts("More at #{url}")
  {:error, error} -> raise error
end
```

## Retries

These are retried up to `max_retries` times:

- rate limits;
- a busy or briefly unavailable service;
- a failed or timed-out analysis;
- network failures.

The client waits as long as the API asks, up to 60 seconds, or else backs off exponentially from
half a second. Quota, suspension, key and validation errors are not retried. Req's own retries
are turned off, so a call is never retried twice over.

A call the API served, but whose answer was lost on the way back, is charged again when it is
retried.

## Caching

The client remembers recent results in memory, so analyzing the same text again returns at once,
without calling the API or being charged. Up to 1,000 results are kept (the least recently used
go first), each for six hours after it was fetched, however often it is read. Errors are never
kept.

The results live in `DetoxifySh.Cache`, a process that owns an ETS table. The `:detoxify_sh`
application starts one when your application starts, and every client shares it, so there is
nothing to set up. Results are kept per API address, so a client of one address never answers
from another address's results. A request's text can be up to 12,000 characters, so at the default
size the cache holds a few tens of megabytes at most.

To size the default cache, or turn it off:

```elixir
config :detoxify_sh, cache: [max_size: 5_000, max_age: :timer.hours(1)]
config :detoxify_sh, cache: false # starts no cache; clients then keep nothing
```

To keep a cache of your own, start one under your supervisor and name it:

```elixir
children = [
  {DetoxifySh.Cache, name: MyApp.DetoxifyCache, max_size: 5_000}
]

DetoxifySh.new(cache: MyApp.DetoxifyCache)
```

`DetoxifySh.new(cache: false)` keeps nothing for that client. `max_size: 0` makes a cache that
keeps nothing; `max_age: :infinity` keeps results until they are pushed out.

## A shared cache: Redis, PostgreSQL, MariaDB and others

Memory is per node. To share results between nodes or services, give `cache` a store. The
client then keeps results there, in place of memory. You pass a connection you already have;
this package depends on no driver.

```elixir
# In your supervisor: {Redix, {System.fetch_env!("REDIS_URL"), [name: :redix]}}

client = DetoxifySh.new(cache: {DetoxifySh.Cache.Redis, conn: :redix})
```

`DetoxifySh.Cache.Redis` takes a [Redix](https://hexdocs.pm/redix) connection, by name or pid,
so it works with Redis, Valkey, KeyDB and Dragonfly. For a pool or a cluster client, name a
module of yours with the same `command/2` as `module:`.

```elixir
store = [repo: MyApp.Repo, dialect: :postgres] # or :mysql (MariaDB too), :sqlite

# Once; or put DetoxifySh.Cache.SQL.statements(store).create_table in a migration.
:ok = DetoxifySh.Cache.SQL.create_table(store)

client = DetoxifySh.new(cache: {DetoxifySh.Cache.SQL, store})
```

`DetoxifySh.Cache.SQL` takes an Ecto repo as `repo:`, or as `conn:` a Postgrex, MyXQL or
Exqlite connection. It uses one table, `detoxify_cache` (`table:` names another), and never
creates it unasked. Rows past their time are never read; call
`DetoxifySh.Cache.SQL.purge_expired(store)` from a scheduled job to delete them.

To use one store for every client, put it in your configuration. The application then starts
no memory cache:

```elixir
# config/runtime.exs
config :detoxify_sh, cache: {DetoxifySh.Cache.Redis, conn: :redix}
```

What a store holds:

- **The key is a hash, never the text**: `detoxify:v4:` and the SHA-256 of the API's address,
  the model and the text. A request that names no model has the key of one that names
  `original`. The value is the scores as JSON.
- **Every Detoxify client uses the same keys and values**, so services in different languages
  share one store.
- **A result is kept six hours** from when it was fetched. `ttl_seconds:` on either store
  changes that.

A store never fails a call. If a read fails, or takes longer than `cache_timeout` (default
250 milliseconds), the client calls the API; if a write does, the result is not kept. Each read
and write runs in a process of its own, which is killed at the limit. Nothing is logged; pass
`on_cache_error` to hear of it:

```elixir
require Logger

DetoxifySh.new(
  cache: {DetoxifySh.Cache.Redis, conn: :redix},
  cache_timeout: 100, # milliseconds
  on_cache_error: fn error, operation ->
    Logger.warning("detoxify cache #{operation}: #{inspect(error)}")
  end
)
```

`operation` is `:get` or `:set`. `error` is what the store returned in `{:error, _}`, the
exception it raised, or `:timeout`. A `{module, function, extra_arguments}` works too, and
suits configuration: `config :detoxify_sh, on_cache_error: {MyApp.Cache, :failed, []}`.

Anything else is a module with two functions:

```elixir
defmodule MyApp.DetoxifyStore do
  @behaviour DetoxifySh.Cache.Store

  @impl true
  def get(key, _options) do
    case MyApp.Memcached.get(key) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      {:ok, nil} -> :miss
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def set(key, value, ttl_seconds, _options) do
    MyApp.Memcached.set(key, value, ttl_seconds) # :ok, or {:error, reason}
  end
end

DetoxifySh.new(cache: {MyApp.DetoxifyStore, []})
```

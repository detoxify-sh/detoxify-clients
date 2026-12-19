defmodule DetoxifySh do
  @moduledoc """
  The Detoxify API: toxicity scores for any text, from one call.

      client = DetoxifySh.new()  # reads DETOXIFY_API_KEY
      {:ok, %DetoxifySh.Result{scores: scores}} = DetoxifySh.analyze(client, "You are a wonderful person")

  Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
  network failures) are retried, waiting as the API asks or backing off. A call the API served
  but whose answer was lost on the way back is charged again when retried.

  Results are kept in memory by `DetoxifySh.Cache`, so analyzing the same text again neither
  calls the API nor is charged. Errors are never kept. To share results between nodes, keep
  them in Redis or a database instead: see `DetoxifySh.Cache.Store`.

  A text longer than one request takes (`max_text_length/0`) is sent as several: see
  `analyze_segments/3`.

  The API has more than one model. Name one for every call with `new(model: "textdetox")`, or
  for one call with `analyze(client, text, model: "textdetox")`; a model other than the
  default may return only `toxicity`, and then the other scores are `nil`.

  Calls are synchronous: run them in a `Task` to do other work meanwhile.

  To have a text scored later, and the result sent to your webhooks, hand it over with
  `submit/4`. `get_result/2` and `wait_for_result/3` fetch a result by its id, and
  `verify_webhook/4` checks a delivery.

  Your API key belongs on your server. For a browser or an app, the server mints a short-lived
  publishable key with `create_publishable_key/2` and sends that instead. An Elixir program
  that itself runs on someone's device is given one, which puts the client in client mode:

      client = DetoxifySh.new(publishable_key: &MyApp.Backend.detoxify_key/0)
  """
  alias DetoxifySh.{
    AsyncResult,
    Client,
    Error,
    PublishableKey,
    Result,
    Submission,
    WebhookEvent,
    Webhooks
  }

  @doc """
  Makes a client. Each option falls back to `config :detoxify_sh, <option>: …`, then to its
  default:

    * `:mode` - `:server`: on your server, with your API key. `:client`: on a device, where
      an API key must never be, with a publishable key your server minted. Left out, a
      client given a `:publishable_key` is in client mode and any other in server mode; say
      it to have it otherwise. In client mode `DETOXIFY_API_KEY` is never read, an API key
      is refused wherever it is given, and the client cannot mint.
    * `:api_key` - server mode. Your API key (`dtx_…`). Defaults to configuration, then the
      `DETOXIFY_API_KEY` environment variable. `nil` calls without a key, with the small
      anonymous allowance.
    * `:publishable_key` - client mode. A publishable key (`dtxp_…`) from your server, or a
      function of no arguments that fetches one, returning the key, `{:ok, key}` or
      `{:error, reason}`. With a function the client fetches a key when it first needs one
      and again when the API says the key has expired, then repeats the request. The key is
      kept for every client with the same `:base_url` and the same function, and calls made
      together share one fetch, so pass a named function (`&MyApp.Backend.detoxify_key/0`)
      or one closure, not a new closure over new values each time. An `{:error, reason}` is
      what the call returns, unchanged, and what the function raises is raised by the call.
      With neither, calls are anonymous.
    * `:base_url` - defaults to `"https://api.detoxify.sh"`.
    * `:timeout` - how long one attempt may take to connect, and to wait for the answer, in
      milliseconds. Default 30,000.
    * `:max_retries` - how many times to retry a call that may succeed if retried. Default 2.
    * `:cache` - `true` (the default) keeps results in the cache the application starts;
      the name of a `DetoxifySh.Cache` you started keeps them there; `false` or `nil` keeps
      none. A store, `{module, options}`, keeps them outside this node's memory, where
      other nodes and services can share them: `{DetoxifySh.Cache.Redis, conn: :redix}`,
      `{DetoxifySh.Cache.SQL, repo: MyApp.Repo, dialect: :postgres}`, or a module of your
      own (see `DetoxifySh.Cache.Store`). Left out, a store in
      `config :detoxify_sh, cache: {module, options}` is used.
    * `:cache_timeout` - how long one read or write of a store may take, in milliseconds.
      Default 250. A slower read is a miss, and a slower write is dropped.
    * `:on_cache_error` - told when a store fails or is too slow: a function of the error
      and `:get` or `:set`, or `{module, function, extra_arguments}`, called with those two
      first. The error is what the store returned in `{:error, _}`, the exception it
      raised, `{:exit | :throw, reason}`, or `:timeout`. Nothing is logged otherwise, and a
      store never fails a call.
    * `:split_long_texts` - `true` (the default) sends a text longer than the model takes in
      one request (`max_text_lengths/0`) as several, cut between sentences where it can be.
      Each segment is a request of its own, and is charged as one. With `false` a long text
      is sent whole and the API refuses it (`DetoxifySh.InvalidRequestError`).
    * `:model` - the model to score with, for every call that does not name one itself:
      `"textdetox"`, say, which reads many languages, returns only `toxicity`, needs a paid
      plan and costs more units. Default: none, which is the API's default model
      (`"original"`).
    * `:req_options` - options passed to `Req.request/1` on every attempt, such as
      `finch: MyApp.Finch` to use your own connection pool.

  A setup the client refuses raises a `DetoxifySh.Error` with the code
  `"invalid_configuration"`: an API key in client mode (as `:api_key` or as the publishable
  key), a publishable key in server mode (as `:api_key` or as `:publishable_key`), or a
  `:device_key`, which this client cannot sign requests with. The error never shows the key.
  """
  @spec new(keyword()) :: Client.t()
  defdelegate new(options \\ []), to: Client

  @doc """
  Scores one piece of text. Returns `{:ok, %DetoxifySh.Result{}}`, or `{:error, exception}`
  with one of the exceptions listed in `DetoxifySh.Error` (or, in client mode, whatever
  `{:error, reason}` the publishable key function returned).

  A text too long for one request is sent in segments (see `:split_long_texts` in `new/1`),
  and each score is the highest among them: a text is as toxic as its worst part. Use
  `analyze_segments/3` for each segment's own scores.

  One option: `:model`, the model to score this text with, in place of the client's (see
  `:model` in `new/1`). A score the model does not return is `nil` in the result.
  """
  @spec analyze(Client.t(), String.t(), keyword()) ::
          {:ok, Result.t()} | {:error, Error.t() | term()}
  defdelegate analyze(client, text, options \\ []), to: Client

  @doc "Like `analyze/3`, but returns the result and raises the error."
  @spec analyze!(Client.t(), String.t(), keyword()) :: Result.t()
  def analyze!(client, text, options \\ []), do: unwrap!(analyze(client, text, options))

  @doc """
  Server mode. Mints a publishable key for a browser or device to call the API with, so your
  API key never leaves your server. Send its `:key` to the client. Its calls count against
  your account exactly as your own do. Minting is free.

  Options, each left to the API's default when not given:

    * `:expires_in` - seconds until the key expires, 60 to 86,400. Default 3,600.
    * `:allowed_origins` - origins the key may be used from, such as
      `"https://app.example.com"` or `"https://*.example.com"`. Browsers enforce this; a
      program can send any origin, so also keep the key short-lived or capped.
    * `:device_key` - locks the key to one device: the thumbprint of the device key the app
      made, as the app sent it to you.
    * `:max_units` - the most units the key may use in its life.
    * `:label` - your own name for whoever the key is for, shown beside its usage. No
      personal data.

  Returns `{:ok, %DetoxifySh.PublishableKey{}}` or `{:error, exception}`. It is retried like
  `analyze/2` and never cached. A client in client mode, or with no API key, gets a
  `DetoxifySh.Error` with the code `"invalid_configuration"`, and nothing is sent.
  """
  @spec create_publishable_key(Client.t(), keyword()) ::
          {:ok, PublishableKey.t()} | {:error, Error.t()}
  defdelegate create_publishable_key(client, options \\ []), to: Client

  @doc "Like `create_publishable_key/2`, but returns the key and raises the error."
  @spec create_publishable_key!(Client.t(), keyword()) :: PublishableKey.t()
  def create_publishable_key!(client, options \\ []),
    do: unwrap!(create_publishable_key(client, options))

  @doc """
  Scores a text segment by segment. Returns `{:ok, results}` with one
  `%DetoxifySh.Result{}` for each segment the text was sent in, in order: always a list, of
  one result when the text fits in one request (or `:split_long_texts` is off). Segments are
  sent one after another; the first error is returned as `{:error, exception}` and nothing
  more is sent. It takes the same option as `analyze/3`, `:model`, and the text is cut at
  that model's own limit (`max_text_lengths/0`).
  """
  @spec analyze_segments(Client.t(), String.t(), keyword()) ::
          {:ok, [Result.t()]} | {:error, Error.t() | term()}
  defdelegate analyze_segments(client, text, options \\ []), to: Client

  @doc "Like `analyze_segments/3`, but returns the results and raises the error."
  @spec analyze_segments!(Client.t(), String.t(), keyword()) :: [Result.t()]
  def analyze_segments!(client, text, options \\ []),
    do: unwrap!(analyze_segments(client, text, options))

  @doc """
  Server mode. Hands a text over to be scored later, and returns at once with the id its
  result will have: `{:ok, %DetoxifySh.Submission{}}`, or `{:error, exception}`. When the
  text is scored, the webhooks of `environment` are each sent the result (check a delivery
  with `verify_webhook/4`); `get_result/2` and `wait_for_result/3` fetch it by the id. Needs a
  paid plan (`DetoxifySh.PermissionDeniedError` with the code `plan_required` otherwise).
  Costs what `analyze/3` costs, once it is scored.

  `environment` is one of your account's environments (`"production"`, say): the webhooks you
  gave that environment in the console are the ones sent the result. It has no default.

  The text is sent whole: one longer than the model takes is refused by the API
  (`DetoxifySh.InvalidRequestError`). Use `submit_large/4` for those. Nothing is read from or
  kept in the cache. It is retried like `analyze/3`.

  One option: `:model`, the model to score this text with, in place of the client's.

  A client in client mode gets a `DetoxifySh.Error` with the code `"invalid_configuration"`,
  and nothing is sent.
  """
  @spec submit(Client.t(), String.t(), String.t(), keyword()) ::
          {:ok, Submission.t()} | {:error, Error.t()}
  defdelegate submit(client, text, environment, options \\ []), to: Client

  @doc "Like `submit/4`, but returns the submission and raises the error."
  @spec submit!(Client.t(), String.t(), String.t(), keyword()) :: Submission.t()
  def submit!(client, text, environment, options \\ []),
    do: unwrap!(submit(client, text, environment, options))

  @doc """
  `submit/4` for a text of any length: a text longer than the model takes is sent in
  segments, cut as `analyze/3` cuts it (whatever `:split_long_texts` says), and each segment
  is a submission of its own, with its own id and its own delivery. Returns
  `{:ok, submissions}`, one `%DetoxifySh.Submission{}` per segment, in order; always a list.

  Segments are sent one after another. The first error is returned as `{:error, exception}`
  and nothing more is sent, but the segments already taken stay taken: they are scored,
  charged and delivered.
  """
  @spec submit_large(Client.t(), String.t(), String.t(), keyword()) ::
          {:ok, [Submission.t()]} | {:error, Error.t()}
  defdelegate submit_large(client, text, environment, options \\ []), to: Client

  @doc "Like `submit_large/4`, but returns the submissions and raises the error."
  @spec submit_large!(Client.t(), String.t(), String.t(), keyword()) :: [Submission.t()]
  def submit_large!(client, text, environment, options \\ []),
    do: unwrap!(submit_large(client, text, environment, options))

  @doc """
  Server mode. The result of an asynchronous call, by the id `submit/4` answered with.
  Returns `{:ok, %DetoxifySh.AsyncResult{}}` whose `:status` is `:pending`, `:completed`
  (with the scores in `:result`) or `:failed` (with why in `:error`). A failed result is
  returned in `{:ok, _}`, not as an error. An id that is not yours, or is no longer kept
  (three days after your last call for it), is `{:error, %DetoxifySh.Error{}}` with the code
  `"not_found"`. Free. It is retried like `analyze/3` and never cached.
  """
  @spec get_result(Client.t(), String.t()) :: {:ok, AsyncResult.t()} | {:error, Error.t()}
  defdelegate get_result(client, id), to: Client

  @doc "Like `get_result/2`, but returns the result and raises the error."
  @spec get_result!(Client.t(), String.t()) :: AsyncResult.t()
  def get_result!(client, id), do: unwrap!(get_result(client, id))

  @doc """
  Server mode. Asks for a result until it is no longer pending, and returns it:
  `{:ok, %DetoxifySh.AsyncResult{}}`, `:completed` or `:failed`. It asks at once, then after
  half a second, then after twice as long each time up to five seconds. Whatever
  `get_result/2` returns as an error ends the wait and is returned unchanged.

  One option: `:timeout`, how long the waits between asks may add up to, in milliseconds.
  Default 60,000. If the next wait would pass it, the answer is
  `{:error, %DetoxifySh.Error{}}` with the code `"wait_timeout"`: the result may still come,
  so ask again later or rely on your webhook.

  The calling process sleeps between asks: run it in a `Task` to do other work meanwhile, or
  to stop waiting early.
  """
  @spec wait_for_result(Client.t(), String.t(), keyword()) ::
          {:ok, AsyncResult.t()} | {:error, Error.t()}
  defdelegate wait_for_result(client, id, options \\ []), to: Client

  @doc "Like `wait_for_result/3`, but returns the result and raises the error."
  @spec wait_for_result!(Client.t(), String.t(), keyword()) :: AsyncResult.t()
  def wait_for_result!(client, id, options \\ []),
    do: unwrap!(wait_for_result(client, id, options))

  @doc """
  The id the result of scoring `text` with `model` has: what `submit/4` answers with for
  them, computed without a request. It needs no client. See `DetoxifySh.Webhooks.result_id/2`.
  """
  @spec result_id(String.t(), String.t() | nil) :: String.t()
  defdelegate result_id(text, model \\ nil), to: Webhooks

  @doc """
  Checks that a request to your webhook came from us, and returns what it says:
  `{:ok, %DetoxifySh.WebhookEvent{}}`, or `{:error, %DetoxifySh.Error{}}` with the code
  `"invalid_webhook"`. It needs no client. See `DetoxifySh.Webhooks.verify/4`.
  """
  @spec verify_webhook(String.t(), Webhooks.headers(), binary(), keyword()) ::
          {:ok, WebhookEvent.t()} | {:error, Error.t()}
  defdelegate verify_webhook(secret, headers, body, options \\ []), to: Webhooks, as: :verify

  @doc "Like `verify_webhook/4`, but returns the event and raises the error."
  @spec verify_webhook!(String.t(), Webhooks.headers(), binary(), keyword()) :: WebhookEvent.t()
  defdelegate verify_webhook!(secret, headers, body, options \\ []), to: Webhooks, as: :verify!

  defp unwrap!({:ok, value}), do: value
  defp unwrap!({:error, exception}) when is_exception(exception), do: raise(exception)

  # Only a publishable key function's own `{:error, reason}` is not an exception.
  defp unwrap!({:error, reason}) do
    raise RuntimeError, "the publishable key function failed: " <> inspect(reason)
  end

  @doc """
  The longest text the API takes in one request when no model is named: 12,000, counted in
  UTF-16 code units, as the API counts. That is not `String.length/1` (graphemes) nor `byte_size/1`: a code point
  above U+FFFF, such as most emoji, counts 2, and every other one counts 1.
  """
  @spec max_text_length() :: pos_integer()
  defdelegate max_text_length(), to: DetoxifySh.Segments

  @doc """
  The longest text each model takes in one request, by the model's name, counted as
  `max_text_length/0` counts. A text for a model that is not listed is cut at
  `max_text_length/0`.
  """
  @spec max_text_lengths() :: %{String.t() => pos_integer()}
  defdelegate max_text_lengths(), to: DetoxifySh.Segments

  @doc "This client's version."
  @spec version() :: String.t()
  defdelegate version(), to: Client
end

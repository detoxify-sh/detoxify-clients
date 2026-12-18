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

  Your API key belongs on your server. For a browser or an app, the server mints a short-lived
  publishable key with `create_publishable_key/2` and sends that instead. An Elixir program
  that itself runs on someone's device is given one, which puts the client in client mode:

      client = DetoxifySh.new(publishable_key: &MyApp.Backend.detoxify_key/0)
  """
  alias DetoxifySh.{Client, Error, PublishableKey, Result}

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

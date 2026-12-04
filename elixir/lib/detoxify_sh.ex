defmodule DetoxifySh do
  @moduledoc """
  The Detoxify API: toxicity scores for any text, from one call.

      client = DetoxifySh.new()  # reads DETOXIFY_API_KEY
      {:ok, %DetoxifySh.Result{scores: scores}} = DetoxifySh.analyze(client, "You are a wonderful person")

  Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
  network failures) are retried, waiting as the API asks or backing off. A call the API served
  but whose answer was lost on the way back is charged again when retried.

  Results are kept in memory by `DetoxifySh.Cache`, so analyzing the same text again neither
  calls the API nor is charged. Errors are never kept.

  A text longer than one request takes (`max_text_length/0`) is sent as several: see
  `analyze_segments/2`.

  Calls are synchronous: run them in a `Task` to do other work meanwhile.
  """
  alias DetoxifySh.{Client, Error, Result}

  @doc """
  Makes a client. Each option falls back to `config :detoxify_sh, <option>: …`, then to its
  default:

    * `:api_key` - your API key (`dtx_…`). Defaults to configuration, then the
      `DETOXIFY_API_KEY` environment variable. `nil` calls without a key, with the small
      anonymous allowance.
    * `:base_url` - defaults to `"https://api.detoxify.sh"`.
    * `:timeout` - how long one attempt may take to connect, and to wait for the answer, in
      milliseconds. Default 30,000.
    * `:max_retries` - how many times to retry a call that may succeed if retried. Default 2.
    * `:cache` - `true` (the default) keeps results in the cache the application starts;
      the name of a `DetoxifySh.Cache` you started keeps them there; `false` or `nil` keeps
      none.
    * `:split_long_texts` - `true` (the default) sends a text longer than the API takes in
      one request (`max_text_length/0`) as several, cut between sentences where it can be.
      Each segment is a request of its own, and is charged as one. With `false` a long text
      is sent whole and the API refuses it (`DetoxifySh.InvalidRequestError`).
    * `:req_options` - options passed to `Req.request/1` on every attempt, such as
      `finch: MyApp.Finch` to use your own connection pool.
  """
  @spec new(keyword()) :: Client.t()
  defdelegate new(options \\ []), to: Client

  @doc """
  Scores one piece of text. Returns `{:ok, %DetoxifySh.Result{}}`, or `{:error, exception}`
  with one of the exceptions listed in `DetoxifySh.Error`.

  A text too long for one request is sent in segments (see `:split_long_texts` in `new/1`),
  and each score is the highest among them: a text is as toxic as its worst part. Use
  `analyze_segments/2` for each segment's own scores.
  """
  @spec analyze(Client.t(), String.t()) :: {:ok, Result.t()} | {:error, Error.t()}
  defdelegate analyze(client, text), to: Client

  @doc "Like `analyze/2`, but returns the result and raises the error."
  @spec analyze!(Client.t(), String.t()) :: Result.t()
  def analyze!(client, text) do
    case analyze(client, text) do
      {:ok, result} -> result
      {:error, exception} -> raise exception
    end
  end

  @doc """
  Scores a text segment by segment. Returns `{:ok, results}` with one
  `%DetoxifySh.Result{}` for each segment the text was sent in, in order: always a list, of
  one result when the text fits in one request (or `:split_long_texts` is off). Segments are
  sent one after another; the first error is returned as `{:error, exception}` and nothing
  more is sent.
  """
  @spec analyze_segments(Client.t(), String.t()) :: {:ok, [Result.t()]} | {:error, Error.t()}
  defdelegate analyze_segments(client, text), to: Client

  @doc "Like `analyze_segments/2`, but returns the results and raises the error."
  @spec analyze_segments!(Client.t(), String.t()) :: [Result.t()]
  def analyze_segments!(client, text) do
    case analyze_segments(client, text) do
      {:ok, results} -> results
      {:error, exception} -> raise exception
    end
  end

  @doc """
  The longest text the API takes in one request: 20,000, counted in UTF-16 code units, as
  the API counts. That is not `String.length/1` (graphemes) nor `byte_size/1`: a code point
  above U+FFFF, such as most emoji, counts 2, and every other one counts 1.
  """
  @spec max_text_length() :: pos_integer()
  defdelegate max_text_length(), to: DetoxifySh.Segments

  @doc "This client's version."
  @spec version() :: String.t()
  defdelegate version(), to: Client
end

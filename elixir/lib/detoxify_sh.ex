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
    * `:req_options` - options passed to `Req.request/1` on every attempt, such as
      `finch: MyApp.Finch` to use your own connection pool.
  """
  @spec new(keyword()) :: Client.t()
  defdelegate new(options \\ []), to: Client

  @doc """
  Scores one piece of text. Returns `{:ok, %DetoxifySh.Result{}}`, or `{:error, exception}`
  with one of the exceptions listed in `DetoxifySh.Error`.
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

  @doc "This client's version."
  @spec version() :: String.t()
  defdelegate version(), to: Client
end

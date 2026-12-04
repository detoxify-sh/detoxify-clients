defmodule DetoxifySh.Client do
  @moduledoc """
  A configured client, made by `DetoxifySh.new/1`. It is plain data: keep one in your
  application's configuration or a module attribute and share it between processes.

  Its inspected form leaves out the API key, so logging a client cannot leak it.
  """
  alias DetoxifySh.{Cache, Error, NetworkError, Result, Scores, Segments}

  @derive {Inspect, except: [:api_key, :sleep]}
  @enforce_keys [
    :base_url,
    :timeout,
    :max_retries,
    :cache,
    :split_long_texts,
    :api_key,
    :sleep,
    :req_options
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          base_url: String.t(),
          timeout: pos_integer(),
          max_retries: non_neg_integer(),
          cache: atom() | nil,
          split_long_texts: boolean(),
          api_key: String.t() | nil,
          sleep: (non_neg_integer() -> any()),
          req_options: keyword()
        }

  @default_base_url "https://api.detoxify.sh"

  @version Mix.Project.config()[:version]

  # Codes that may succeed if the same call is made again.
  @retried_codes ~w(rate_limited overloaded auth_unavailable metering_unavailable
                    analysis_failed analysis_timeout)

  # The longest wait a Retry-After can ask for; a longer one is waited this long.
  @max_retry_after_seconds 60

  @doc false
  def version, do: @version

  @doc false
  def default_base_url, do: @default_base_url

  @doc false
  @spec new(keyword()) :: t()
  def new(options \\ []) do
    # Leaving it out falls back to configuration, then the environment; `nil` means no key.
    api_key =
      case Keyword.fetch(options, :api_key) do
        {:ok, key} ->
          key

        :error ->
          case Application.fetch_env(:detoxify_sh, :api_key) do
            {:ok, key} -> key
            :error -> System.get_env("DETOXIFY_API_KEY")
          end
      end

    unless is_nil(api_key) or is_binary(api_key) do
      raise ArgumentError, ":api_key must be a string or nil"
    end

    base_url = setting(options, :base_url, @default_base_url)
    timeout = setting(options, :timeout, 30_000)
    max_retries = setting(options, :max_retries, 2)
    split_long_texts = setting(options, :split_long_texts, true)

    unless is_binary(base_url), do: raise(ArgumentError, ":base_url must be a string")

    unless is_integer(timeout) and timeout > 0 do
      raise ArgumentError, ":timeout must be milliseconds, more than 0"
    end

    unless is_integer(max_retries) and max_retries >= 0 do
      raise ArgumentError, ":max_retries must be a whole number, 0 or more"
    end

    unless is_boolean(split_long_texts) do
      raise ArgumentError, ":split_long_texts must be true or false"
    end

    %__MODULE__{
      api_key: if(api_key == "", do: nil, else: api_key),
      base_url: String.trim_trailing(base_url, "/"),
      timeout: timeout,
      max_retries: max_retries,
      cache: cache(Keyword.get(options, :cache, true)),
      split_long_texts: split_long_texts,
      # How to wait before a retry, given milliseconds. For tests; the default waits.
      sleep: Keyword.get(options, :sleep, &Process.sleep/1),
      req_options: Keyword.get(options, :req_options, [])
    }
  end

  defp setting(options, name, default) do
    Keyword.get_lazy(options, name, fn -> Application.get_env(:detoxify_sh, name, default) end)
  end

  defp cache(true), do: Cache
  defp cache(false), do: nil
  defp cache(nil), do: nil
  defp cache(name) when is_atom(name), do: name

  defp cache(other) do
    raise ArgumentError,
          ":cache must be true, false, nil or the name of a DetoxifySh.Cache, got: " <>
            inspect(other)
  end

  @doc false
  @spec analyze(t(), String.t()) :: {:ok, Result.t()} | {:error, Error.t()}
  def analyze(%__MODULE__{} = client, text) do
    with {:ok, [%Result{} = first | others]} <- analyze_segments(client, text) do
      # A text is as toxic as its worst part.
      scores =
        Enum.reduce(others, first.scores, fn other, highest ->
          Map.merge(highest, other.scores, fn
            :__struct__, module, _module -> module
            _field, one, another -> max(one, another)
          end)
        end)

      {:ok, %Result{first | scores: scores}}
    end
  end

  @doc false
  @spec analyze_segments(t(), String.t()) :: {:ok, [Result.t()]} | {:error, Error.t()}
  def analyze_segments(%__MODULE__{} = client, text) when is_binary(text) do
    unless String.valid?(text) do
      raise ArgumentError, "the text to analyze must be a UTF-8 string"
    end

    segments = if client.split_long_texts, do: Segments.segments_of(text), else: [text]

    # One after another, stopping at the first error: a segment is charged when it is
    # served, so nothing is sent that a failure has already made useless.
    segments
    |> Enum.reduce_while([], fn segment, results ->
      case analyze_one(client, segment) do
        {:ok, result} -> {:cont, [result | results]}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:error, error} -> {:error, error}
      results -> {:ok, Enum.reverse(results)}
    end
  end

  def analyze_segments(%__MODULE__{}, text) do
    raise ArgumentError, "the text to analyze must be a string, got: #{inspect(text)}"
  end

  # One request's worth of text: from the cache, or from the API with retries.
  defp analyze_one(client, text) do
    # The default cache is shared by every client in the node, so a result is kept per API,
    # not only per text: a client of one address never answers from another's results.
    key = {client.base_url, text}

    case client.cache && Cache.get(client.cache, key) do
      {:ok, result} ->
        {:ok, result}

      _ ->
        with {:ok, result} <- call(client, Jason.encode!(%{text: text}), 0) do
          if client.cache, do: Cache.put(client.cache, key, result)
          {:ok, result}
        end
    end
  end

  defp call(client, body, retry) do
    max_retries = client.max_retries

    case attempt(client, body) do
      {:ok, result} ->
        {:ok, result}

      {:error, error, retry?} when not retry? ->
        {:error, error}

      {:error, error, _retry?} when retry >= max_retries ->
        {:error, error}

      {:error, error, true} ->
        seconds =
          case error.retry_after do
            nil -> 0.5 * 2 ** retry * (0.5 + :rand.uniform())
            asked -> min(asked, @max_retry_after_seconds)
          end

        client.sleep.(round(seconds * 1000))
        call(client, body, retry + 1)
    end
  end

  defp attempt(client, body) do
    request =
      [
        method: :post,
        url: client.base_url <> "/v1/analyze",
        headers: headers(client),
        body: body,
        # The retry rules are this client's own (see call/3), and Req's would retry again
        # underneath them. Redirects are not followed: the API never sends one, and following
        # one would carry the key elsewhere. The body is decoded here, whatever it claims to be.
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: client.timeout,
        connect_options: [timeout: client.timeout]
      ]
      |> Keyword.merge(client.req_options)

    # Req refuses :connect_options beside a named Finch pool, whose own settings then apply.
    request =
      if Keyword.has_key?(client.req_options, :finch),
        do: Keyword.delete(request, :connect_options),
        else: request

    case Req.request(request) do
      {:ok, response} ->
        read(response.status, retry_after(response), response.body)

      {:error, exception} ->
        {:error, network_error(exception, client.timeout), true}
    end
  end

  defp headers(client) do
    agent =
      "detoxify-sh-elixir/#{@version} (elixir/#{System.version()}; otp/#{System.otp_release()})"

    [
      {"accept", "application/json"},
      {"content-type", "application/json"},
      {"user-agent", agent}
    ] ++ if(client.api_key, do: [{"authorization", "Bearer " <> client.api_key}], else: [])
  end

  defp network_error(%Req.TransportError{reason: :timeout}, timeout) do
    network("The API did not answer within #{timeout} ms.")
  end

  defp network_error(%Req.TransportError{reason: reason}, _timeout) do
    network("The API could not be reached (#{inspect(reason)}).")
  end

  defp network_error(_exception, _timeout), do: network("The API could not be reached.")

  defp network(message) do
    %NetworkError{
      message: message,
      code: nil,
      status: nil,
      details: nil,
      help_url: nil,
      retry_after: nil
    }
  end

  defp read(200, retry_after, body) do
    case result(decode(body)) do
      {:ok, result} -> {:ok, result}
      :error -> {:error, unexpected(200, retry_after), false}
    end
  end

  defp read(status, retry_after, body) do
    case decode(body) do
      %{"error" => %{"code" => code, "message" => message} = error}
      when is_binary(code) and is_binary(message) ->
        exception =
          Error.for_code(code,
            message: message,
            status: status,
            details: details(error["details"]),
            help_url: if(is_binary(error["help_url"]), do: error["help_url"]),
            retry_after: retry_after
          )

        {:error, exception, code in @retried_codes}

      _ ->
        # Not the API's answer: likely a proxy's page in front of it, worth retrying if it
        # says the API was unreachable.
        {:error, unexpected(status, retry_after), status in 502..504}
    end
  end

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      {:error, _} -> nil
    end
  end

  defp decode(_body), do: nil

  defp result(%{"model" => model, "scores" => %{} = scores}) when is_binary(model) do
    values = for field <- Scores.fields(), do: {field, scores[Atom.to_string(field)]}

    if Enum.all?(values, fn {_field, value} -> is_number(value) end) do
      {:ok,
       %Result{
         model: model,
         scores: struct!(Scores, for({field, value} <- values, do: {field, value / 1}))
       }}
    else
      :error
    end
  end

  defp result(_json), do: :error

  defp details(list) when is_list(list) do
    for %{} = detail <- list, do: %{path: text(detail["path"]), message: text(detail["message"])}
  end

  defp details(_details), do: nil

  defp text(value) when is_binary(value), do: value
  defp text(value), do: inspect(value)

  defp unexpected(status, retry_after) do
    %Error{
      message: "The API answered with an unexpected response (HTTP #{status}).",
      code: "unexpected_response",
      status: status,
      details: nil,
      help_url: nil,
      retry_after: retry_after
    }
  end

  # Retry-After in seconds, from either form it may take (seconds, or an HTTP date).
  defp retry_after(response) do
    case Req.Response.get_header(response, "retry-after") do
      [value | _] -> parse_retry_after(String.trim(value))
      [] -> nil
    end
  end

  defp parse_retry_after(""), do: nil

  defp parse_retry_after(value) do
    if value =~ ~r/^\d+$/ do
      String.to_integer(value)
    else
      case http_date(value) do
        nil ->
          nil

        at ->
          seconds =
            :calendar.datetime_to_gregorian_seconds(at) -
              :calendar.datetime_to_gregorian_seconds(:calendar.universal_time())

          max(0, seconds)
      end
    end
  end

  defp http_date(value) do
    case :httpd_util.convert_request_date(String.to_charlist(value)) do
      {{_, _, _}, {_, _, _}} = at -> at
      _ -> nil
    end
  rescue
    _ -> nil
  end
end

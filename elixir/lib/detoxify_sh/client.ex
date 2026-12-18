defmodule DetoxifySh.Client do
  @moduledoc """
  A configured client, made by `DetoxifySh.new/1`. It is plain data: keep one in your
  application's configuration or a module attribute and share it between processes.

  Its inspected form leaves out the API key and the publishable key, so logging a client
  cannot leak either.
  """
  alias DetoxifySh.{
    Cache,
    Error,
    KeyStore,
    NetworkError,
    PublishableKey,
    Result,
    Scores,
    Segments
  }

  @derive {Inspect, except: [:api_key, :publishable_key, :sleep]}
  @enforce_keys [
    :mode,
    :base_url,
    :timeout,
    :max_retries,
    :cache,
    :cache_timeout,
    :on_cache_error,
    :split_long_texts,
    :model,
    :api_key,
    :publishable_key,
    :sleep,
    :req_options
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          mode: :server | :client,
          base_url: String.t(),
          timeout: pos_integer(),
          max_retries: non_neg_integer(),
          cache: atom() | {module(), Cache.Store.options()} | nil,
          cache_timeout: pos_integer(),
          on_cache_error:
            (term(), Cache.Store.operation() -> any()) | {module(), atom(), [term()]} | nil,
          split_long_texts: boolean(),
          model: String.t() | nil,
          api_key: String.t() | nil,
          publishable_key: String.t() | (-> term()) | nil,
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

  @api_key_prefix "dtx_"
  @publishable_key_prefix "dtxp_"

  @create_options [:expires_in, :allowed_origins, :device_key, :max_units, :label]

  # The model whose answer always has every score.
  @original_model "original"

  @doc false
  @spec new(keyword()) :: t()
  def new(options \\ []) do
    publishable_key = setting(options, :publishable_key, nil)
    publishable_key = if publishable_key == "", do: nil, else: publishable_key

    # A publishable key says where the client is: nobody need say it twice.
    mode = setting(options, :mode, nil) || if(publishable_key, do: :client, else: :server)

    unless mode in [:server, :client] do
      raise ArgumentError, ":mode must be :server or :client, got: #{inspect(mode)}"
    end

    # Leaving it out falls back to configuration, then (in server mode only) the environment;
    # `nil` means no key. In client mode the environment is not read at all: it may hold the
    # key of a server the same code also runs on.
    api_key =
      case Keyword.fetch(options, :api_key) do
        {:ok, key} ->
          key

        :error ->
          case Application.fetch_env(:detoxify_sh, :api_key) do
            {:ok, key} -> key
            :error -> if mode == :server, do: System.get_env("DETOXIFY_API_KEY")
          end
      end

    unless is_nil(api_key) or is_binary(api_key) do
      raise ArgumentError, ":api_key must be a string or nil"
    end

    api_key = if api_key == "", do: nil, else: api_key

    unless is_nil(publishable_key) or is_binary(publishable_key) or
             is_function(publishable_key, 0) do
      raise ArgumentError, ":publishable_key must be a string, a function of no arguments or nil"
    end

    # This client does not sign requests, so it could only send a device-locked key unsigned
    # and have every call refused. Saying so here is kinder than a 403 later.
    unless is_nil(setting(options, :device_key, nil)) do
      raise Error.configuration(
              "This client cannot sign requests with a device key, so it cannot use a " <>
                "publishable key locked to a device. To lock a key you mint to a device, " <>
                "pass device_key: to create_publishable_key/2."
            )
    end

    case mode do
      :client ->
        if api_key do
          raise Error.configuration(
                  "An API key must not be used in client mode: anyone using the app or " <>
                    "device could read it. Mint a publishable key on your server " <>
                    "(create_publishable_key/2) and pass it as :publishable_key."
                )
        end

        with key when is_binary(key) <- publishable_key,
             {:error, error} <- checked_publishable_key(key),
             do: raise(error)

      :server ->
        if api_key && String.starts_with?(api_key, @publishable_key_prefix) do
          raise Error.configuration(
                  "A publishable key is for client mode: pass it as :publishable_key."
                )
        end

        if publishable_key do
          raise Error.configuration(
                  ":publishable_key is for client mode: leave :mode out, or set mode: :client."
                )
        end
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

    model = checked_model(setting(options, :model, nil))

    cache_timeout = setting(options, :cache_timeout, Cache.Store.default_timeout())
    on_cache_error = setting(options, :on_cache_error, nil)

    unless is_integer(cache_timeout) and cache_timeout > 0 do
      raise ArgumentError, ":cache_timeout must be milliseconds, more than 0"
    end

    unless is_nil(on_cache_error) or is_function(on_cache_error, 2) or
             match?({m, f, a} when is_atom(m) and is_atom(f) and is_list(a), on_cache_error) do
      raise ArgumentError,
            ":on_cache_error must be a function of an error and :get or :set, " <>
              "or {module, function, extra_arguments}"
    end

    %__MODULE__{
      mode: mode,
      api_key: api_key,
      publishable_key: publishable_key,
      base_url: String.trim_trailing(base_url, "/"),
      timeout: timeout,
      max_retries: max_retries,
      cache: cache(Keyword.get_lazy(options, :cache, &configured_cache/0)),
      cache_timeout: cache_timeout,
      on_cache_error: on_cache_error,
      split_long_texts: split_long_texts,
      model: model,
      # How to wait before a retry, given milliseconds. For tests; the default waits.
      sleep: Keyword.get(options, :sleep, &Process.sleep/1),
      req_options: Keyword.get(options, :req_options, [])
    }
  end

  defp setting(options, name, default) do
    Keyword.get_lazy(options, name, fn -> Application.get_env(:detoxify_sh, name, default) end)
  end

  # `config :detoxify_sh, cache:` sizes the application's memory cache, or turns it off; only
  # a store there is a setting of the client's. Anything else leaves the client's default.
  defp configured_cache do
    case Application.get_env(:detoxify_sh, :cache) do
      {module, _options} = store when is_atom(module) -> store
      _ -> true
    end
  end

  defp cache(true), do: Cache
  defp cache(false), do: nil
  defp cache(nil), do: nil
  defp cache(name) when is_atom(name), do: name
  defp cache({module, _options} = store) when is_atom(module), do: Cache.Store.new!(store)

  defp cache(other) do
    raise ArgumentError,
          ":cache must be true, false, nil, the name of a DetoxifySh.Cache or a store " <>
            "({module, options}), got: " <> inspect(other)
  end

  # A model's name as given, or nil for none; anything else is a mistake in the call.
  defp checked_model(nil), do: nil
  defp checked_model(model) when is_binary(model) and model != "", do: model

  defp checked_model(other) do
    raise ArgumentError,
          ":model must be the name of a model, such as \"textdetox\", got: #{inspect(other)}"
  end

  # A publishable key as given or fetched, or the reason it cannot be one. The reason never
  # holds the key.
  defp checked_publishable_key(key) when is_binary(key) and key != "" do
    if String.starts_with?(key, @api_key_prefix) do
      {:error,
       Error.configuration(
         "That is an API key, not a publishable key. An API key must never reach an app or " <>
           "device: have your server mint a publishable key (create_publishable_key/2) and " <>
           "send that."
       )}
    else
      {:ok, key}
    end
  end

  defp checked_publishable_key(_key) do
    {:error, Error.configuration("The publishable key must be a string (dtxp_…).")}
  end

  @doc false
  @spec create_publishable_key(t(), keyword()) :: {:ok, PublishableKey.t()} | {:error, Error.t()}
  def create_publishable_key(%__MODULE__{} = client, options \\ []) do
    options = Keyword.validate!(options, @create_options)

    cond do
      client.mode != :server ->
        {:error,
         Error.configuration(
           "A client in client mode cannot mint publishable keys: do it on your server."
         )}

      is_nil(client.api_key) ->
        {:error, Error.configuration("Minting a publishable key needs your API key.")}

      true ->
        # Only what was given, under the API's names: the API has its own defaults.
        body = for {name, value} <- options, not is_nil(value), into: %{}, do: {name, value}
        call(client, "/v1/publishable-keys", Jason.encode!(body), &publishable_key/1)
    end
  end

  @doc false
  @spec analyze(t(), String.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def analyze(%__MODULE__{} = client, text, options \\ []) do
    with {:ok, [%Result{} = first | others]} <- analyze_segments(client, text, options) do
      # A text is as toxic as its worst part. Only the scores the model has: one it does not
      # return stays absent.
      scores =
        Enum.reduce(others, first.scores, fn other, highest ->
          Map.merge(highest, other.scores, fn
            :__struct__, module, _module -> module
            _field, one, another when is_nil(one) or is_nil(another) -> one
            _field, one, another -> max(one, another)
          end)
        end)

      {:ok, %Result{first | scores: scores}}
    end
  end

  @doc false
  @spec analyze_segments(t(), String.t(), keyword()) :: {:ok, [Result.t()]} | {:error, term()}
  def analyze_segments(client, text, options \\ [])

  def analyze_segments(%__MODULE__{} = client, text, options) when is_binary(text) do
    unless String.valid?(text) do
      raise ArgumentError, "the text to analyze must be a UTF-8 string"
    end

    # The call's model wins over the client's.
    model = checked_model(Keyword.validate!(options, [:model])[:model]) || client.model
    limit = Segments.max_text_length_of(model)
    segments = if client.split_long_texts, do: Segments.segments_of(text, limit), else: [text]

    # One after another, stopping at the first error: a segment is charged when it is
    # served, so nothing is sent that a failure has already made useless.
    segments
    |> Enum.reduce_while([], fn segment, results ->
      case analyze_one(client, segment, model) do
        {:ok, result} -> {:cont, [result | results]}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:error, error} -> {:error, error}
      results -> {:ok, Enum.reverse(results)}
    end
  end

  def analyze_segments(%__MODULE__{}, text, _options) do
    raise ArgumentError, "the text to analyze must be a string, got: #{inspect(text)}"
  end

  # One request's worth of text: from the cache, or from the API with retries.
  defp analyze_one(%__MODULE__{cache: {store, options}} = client, text, model) do
    key = Cache.Store.key(client.base_url, text, model)

    with {:ok, value} <- store_call(client, :get, store, [key, options]),
         {:ok, result} <- result(decode(value)) do
      {:ok, result}
    else
      # A miss, a failure, or something kept there that is not a result.
      _ ->
        with {:ok, result} <- call(client, "/v1/analyze", body(text, model), &result/1) do
          # Waited for, up to the limit, so the result is kept by the time the caller has it.
          ttl = Cache.Store.ttl_seconds()
          store_call(client, :set, store, [key, Cache.Store.encode(result), ttl, options])
          {:ok, result}
        end
    end
  end

  defp analyze_one(client, text, model) do
    # The default cache is shared by every client in the node, so a result is kept per API,
    # not only per text: a client of one address never answers from another's results. One
    # model's result is never another's, nor no model's: a key with a model is a tuple of
    # another size, which no text can make.
    key = if model, do: {client.base_url, model, text}, else: {client.base_url, text}

    case client.cache && Cache.get(client.cache, key) do
      {:ok, result} ->
        {:ok, result}

      _ ->
        with {:ok, result} <- call(client, "/v1/analyze", body(text, model), &result/1) do
          if client.cache, do: Cache.put(client.cache, key, result)
          {:ok, result}
        end
    end
  end

  # No model named is no `model` sent: the request it always was.
  defp body(text, nil), do: Jason.encode!(%{text: text})
  defp body(text, model), do: Jason.encode!(%{text: text, model: model})

  # One read or write of the store. Whatever goes wrong is reported and answers `:miss`.
  defp store_call(client, operation, store, arguments) do
    case Cache.Store.call(store, operation, arguments, client.cache_timeout) do
      {:ok, value} when operation == :get and is_binary(value) ->
        {:ok, value}

      {:error, reason} ->
        report(client.on_cache_error, reason, operation)
        :miss

      _ ->
        :miss
    end
  end

  defp report(nil, _reason, _operation), do: :ok

  defp report(hook, reason, operation) do
    case hook do
      {module, function, extra} -> apply(module, function, [reason, operation | extra])
      function -> function.(reason, operation)
    end
  rescue
    # A hook that fails must not fail the call either.
    _ -> :ok
  catch
    _kind, _reason -> :ok
  end

  # One call to the API: its attempts, the waits between them, and one change of key.
  defp call(client, path, body, read) do
    with {:ok, credential} <- credential(client, nil) do
      call(client, {path, body, read}, credential, 0, false)
    end
  end

  defp call(client, {path, body, read} = request, credential, retry, refreshed?) do
    max_retries = client.max_retries

    case attempt(client, path, body, read, credential) do
      {:ok, result} ->
        {:ok, result}

      # An expired publishable key is not a failure to wait out: get another and send the
      # request again at once. Once for each call, so a server handing out dead keys ends in
      # its error, not in a loop.
      {:error, %{code: "publishable_key_expired"}, _retry?}
      when is_function(client.publishable_key) and is_binary(credential) and not refreshed? ->
        with {:ok, fresh} <- credential(client, credential) do
          call(client, request, fresh, retry, true)
        end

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
        call(client, request, credential, retry + 1, refreshed?)
    end
  end

  # The key to send: the API key, or the publishable key, fetched if there is none yet or if
  # the one kept is `stale` (it has just been refused as expired).
  defp credential(%__MODULE__{mode: :server, api_key: key}, _stale), do: {:ok, key}

  defp credential(%__MODULE__{publishable_key: fetch} = client, stale) when is_function(fetch) do
    # Kept per address and function, not per client: a client is often made where it is used,
    # and each of those is the same client as far as its key goes. Clients with different
    # functions never share a key.
    KeyStore.fetch({client.base_url, fetch}, fn -> fetched(fetch.()) end, stale)
  end

  defp credential(%__MODULE__{publishable_key: key}, _stale), do: {:ok, key}

  defp fetched({:ok, key}), do: checked_publishable_key(key)
  defp fetched({:error, reason}), do: {:error, reason}
  defp fetched(key), do: checked_publishable_key(key)

  defp attempt(client, path, body, read, credential) do
    request =
      [
        method: :post,
        url: client.base_url <> path,
        headers: headers(credential),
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
        read(response.status, retry_after(response), response.body, read)

      {:error, exception} ->
        {:error, network_error(exception, client.timeout), true}
    end
  end

  defp headers(credential) do
    agent =
      "detoxify-sh-elixir/#{@version} (elixir/#{System.version()}; otp/#{System.otp_release()})"

    [
      {"accept", "application/json"},
      {"content-type", "application/json"},
      {"user-agent", agent}
    ] ++ if(credential, do: [{"authorization", "Bearer " <> credential}], else: [])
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

  defp read(200, retry_after, body, read) do
    case read.(decode(body)) do
      {:ok, result} -> {:ok, result}
      :error -> {:error, unexpected(200, retry_after), false}
    end
  end

  defp read(status, retry_after, body, _read) do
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

  # The default model must have its six scores. Any other must have `toxicity`. Either has
  # whichever of the rest it sent as numbers.
  defp result(%{"model" => model, "scores" => %{} = scores}) when is_binary(model) do
    values =
      for field <- Scores.fields(),
          value = scores[Atom.to_string(field)],
          is_number(value),
          do: {field, value / 1}

    needed = if model == @original_model, do: Scores.original_fields(), else: [:toxicity]

    if Enum.all?(needed, &Keyword.has_key?(values, &1)) do
      {:ok, %Result{model: model, scores: struct!(Scores, values)}}
    else
      :error
    end
  end

  defp result(_json), do: :error

  defp publishable_key(%{"id" => id, "publishable_key" => key, "expires_at" => expires_at} = json)
       when is_binary(id) and is_binary(key) and is_binary(expires_at) do
    origins = json["allowed_origins"]

    {:ok,
     %PublishableKey{
       id: id,
       key: key,
       expires_at: expires_at,
       allowed_origins: if(is_list(origins), do: Enum.filter(origins, &is_binary/1)),
       device_key: if(is_binary(json["device_key"]), do: json["device_key"]),
       max_units: if(is_integer(json["max_units"]), do: json["max_units"]),
       label: if(is_binary(json["label"]), do: json["label"])
     }}
  end

  defp publishable_key(_json), do: :error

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

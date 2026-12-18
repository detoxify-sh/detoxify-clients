defmodule DetoxifySh.Cache.Store do
  @moduledoc """
  Somewhere to keep results other than this node's memory: Redis, a database table, anything
  that can keep a string under a key for a while. Give one as the `:cache` option, as
  `{module, options}`, and every node and service that shares it shares the results:

      DetoxifySh.new(cache: {DetoxifySh.Cache.Redis, conn: :redix})

  `DetoxifySh.Cache.Redis` and `DetoxifySh.Cache.SQL` make one from a connection you already
  have. Anything else is a module with two functions:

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
          MyApp.Memcached.set(key, value, ttl: ttl_seconds)
        end
      end

      DetoxifySh.new(cache: {MyApp.DetoxifyStore, []})

  A store never fails a call. A `get` that returns an error, raises, exits, throws or is slow
  is a miss, and a `set` that does is dropped (see `:cache_timeout` and `:on_cache_error` in
  `DetoxifySh.new/1`). Each call runs in a process of its own, which is killed if it takes
  longer than the limit.

  The key is `detoxify:v1:` and a SHA-256 (see `key/3`), never the text; for a request that
  names a model it is `detoxify:v3:` and a SHA-256 that takes in the model too. The value is
  the scores as JSON. Every Detoxify client, in every language, uses the same keys and values.
  """

  @typedoc "What the store was given in `cache: {module, options}`, or what its `c:init/1` made of it."
  @type options :: term()

  @typedoc "Which operation of a store failed."
  @type operation :: :get | :set

  @doc "The string kept under `key`, or `:miss`."
  @callback get(key :: String.t(), options()) :: {:ok, String.t()} | :miss | {:error, term()}

  @doc "Keeps `value` under `key` for `ttl_seconds`."
  @callback set(
              key :: String.t(),
              value :: String.t(),
              ttl_seconds :: pos_integer(),
              options()
            ) ::
              :ok | {:error, term()}

  @doc """
  Optional. Called once by `DetoxifySh.new/1` with the options given; what it returns is what
  `c:get/2` and `c:set/4` are given. The place to refuse bad options, by raising.
  """
  @callback init(options :: term()) :: options()

  @optional_callbacks init: 1

  @key_prefix "detoxify:v1:"
  # The prefix of a key for a request that names a model.
  @model_key_prefix "detoxify:v3:"
  @ttl_seconds 6 * 60 * 60
  @timeout 250

  @doc false
  def key_prefix, do: @key_prefix

  @doc false
  def model_key_prefix, do: @model_key_prefix

  @doc false
  def ttl_seconds, do: @ttl_seconds

  @doc false
  def default_timeout, do: @timeout

  @doc """
  The key a result is kept under: a hash of the API's address and the text, never the text
  itself, so a store holds nothing a person wrote. `model` is the model the request names,
  or `nil` when it names none.
  """
  @spec key(String.t(), String.t(), String.t() | nil) :: String.t()
  def key(base_url, text, model \\ nil)

  # With no model named the key is what it was before there were models to name, so results
  # kept then are still found. A named model has a prefix and a hash of its own.
  def key(base_url, text, nil) do
    @key_prefix <> hash([String.trim_trailing(base_url, "/"), "\n", text])
  end

  def key(base_url, text, model) when is_binary(model) do
    @model_key_prefix <> hash([String.trim_trailing(base_url, "/"), "\n", model, "\n", text])
  end

  defp hash(data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  @doc false
  # A result as a store keeps it: the API's own JSON, and nothing else.
  @spec encode(DetoxifySh.Result.t()) :: String.t()
  def encode(%DetoxifySh.Result{model: model, scores: scores}) do
    # The scores the result has, in the API's order.
    fields =
      for field <- DetoxifySh.Scores.fields(),
          value = Map.fetch!(scores, field),
          not is_nil(value),
          do: {field, value}

    Jason.encode!(Jason.OrderedObject.new(model: model, scores: Jason.OrderedObject.new(fields)))
  end

  @doc false
  # `{module, options}` as given to `DetoxifySh.new/1`, checked and initialized.
  @spec new!({module(), term()}) :: {module(), options()}
  def new!({module, options}) when is_atom(module) do
    unless Code.ensure_loaded?(module) and function_exported?(module, :get, 2) and
             function_exported?(module, :set, 4) do
      raise ArgumentError,
            "a cache store must be a module with get/2 and set/4 " <>
              "(see DetoxifySh.Cache.Store), got: #{inspect(module)}"
    end

    {module, if(function_exported?(module, :init, 1), do: module.init(options), else: options)}
  end

  @doc false
  # One read or write of a store, which may fail, raise, exit, throw or never answer. It runs
  # in a process of its own, not linked, so that none of those reaches the caller and a call
  # that takes too long can be abandoned: `{:error, reason}` is all the caller sees.
  @spec call(module(), atom(), [term()], pos_integer()) :: term() | {:error, term()}
  def call(module, function, arguments, timeout) do
    parent = self()
    ref = make_ref()
    # As a Task would: lets a store find what the caller owns, such as a connection checked
    # out for a test.
    callers = [parent | Process.get(:"$callers", [])]

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)

        answer =
          try do
            apply(module, function, arguments)
          rescue
            exception -> {:error, exception}
          catch
            kind, reason -> {:error, {kind, reason}}
          end

        send(parent, {ref, answer})
      end)

    receive do
      {^ref, answer} ->
        Process.demonitor(monitor, [:flush])
        answer

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:exit, reason}}
    after
      timeout ->
        Process.exit(pid, :kill)

        # Its last words, if it answered just then, come before the news of its death.
        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
        end

        receive do
          {^ref, _answer} -> :ok
        after
          0 -> :ok
        end

        {:error, :timeout}
    end
  end
end

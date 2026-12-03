defmodule DetoxifySh.Cache do
  @moduledoc """
  Keeps recent results in memory, so analyzing the same text again neither calls the API nor is
  charged (the API charges for its own cache hits).

  A cache is a process owning an ETS table. The `:detoxify_sh` application starts one, named
  `DetoxifySh.Cache`, which every client uses unless told otherwise, so caching works with no
  setup. To size one differently, or to keep one part of an application's results apart, start
  your own under your supervisor and name it in `DetoxifySh.new/1`:

      children = [
        {DetoxifySh.Cache, name: MyApp.DetoxifyCache, max_size: 5_000}
      ]

      DetoxifySh.new(cache: MyApp.DetoxifyCache)

  The default cache takes the same options from `config :detoxify_sh, cache: [...]`;
  `config :detoxify_sh, cache: false` does not start it.

  Options:

    * `:name` - required: the process's and the ETS table's name.
    * `:max_size` - how many results to keep; the least recently used goes first. Default
      1,000; 0 keeps none.
    * `:max_age` - how long a result is kept after it was fetched, in milliseconds, however
      often it is read. Default six hours; `:infinity` keeps it until it is pushed out.

  Lookups read the table directly from the calling process, so concurrent callers do not queue
  behind each other; only storing a result, and noting that one was read, go through the
  process.
  """
  use GenServer

  @default_max_size 1000
  @default_max_age :timer.hours(6)

  # The table holds `{key, value, expires_at, tick}` rows and one `{@clock, now}` row, so a
  # caller can tell an expired row without asking the process. Keys are never atoms.
  @clock :"$clock"

  @doc false
  def default_max_size, do: @default_max_size

  @doc false
  def default_max_age, do: @default_max_age

  def child_spec(options) do
    # One id per name, so a supervisor can hold several caches.
    %{
      id: {__MODULE__, Keyword.fetch!(options, :name)},
      start: {__MODULE__, :start_link, [options]}
    }
  end

  @doc "Starts a cache. See the module documentation for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    name = Keyword.fetch!(options, :name)

    unless is_atom(name) and name not in [nil, true, false] do
      raise ArgumentError, "a cache's :name must be a module-like atom, got: #{inspect(name)}"
    end

    max_size = Keyword.get(options, :max_size, @default_max_size)
    max_age = Keyword.get(options, :max_age, @default_max_age)

    unless is_integer(max_size) and max_size >= 0 do
      raise ArgumentError, "cache :max_size must be a whole number, 0 or more"
    end

    unless max_age == :infinity or (is_integer(max_age) and max_age > 0) do
      raise ArgumentError, "cache :max_age must be milliseconds, more than 0, or :infinity"
    end

    # :now is a monotonic clock in milliseconds, for tests.
    now = Keyword.get(options, :now, fn -> System.monotonic_time(:millisecond) end)

    GenServer.start_link(__MODULE__, {name, max_size, max_age, now}, name: name)
  end

  @doc """
  The value kept for `key`, or `:miss`. A cache that is not running is a miss, so a client keeps
  working without one.
  """
  @spec get(atom(), term()) :: {:ok, term()} | :miss
  def get(cache, key) do
    case :ets.lookup(cache, key) do
      [{^key, value, expires_at, _tick}] ->
        if expires_at != :infinity and now(cache) >= expires_at do
          GenServer.cast(cache, {:expire, key, expires_at})
          :miss
        else
          # Reading makes the entry recently used but does not extend its life, so a result
          # read constantly is still refetched after max_age (and a new model is picked up).
          GenServer.cast(cache, {:touch, key})
          {:ok, value}
        end

      [] ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Keeps `value` for `key`. Does nothing if the cache is not running."
  @spec put(atom(), term(), term()) :: :ok
  def put(cache, key, value) do
    GenServer.call(cache, {:put, key, value})
  catch
    :exit, _ -> :ok
  end

  @doc "How many results the cache holds, expired ones included until they are noticed."
  @spec size(atom()) :: non_neg_integer()
  def size(cache), do: GenServer.call(cache, :size)

  @doc "Forgets every result."
  @spec clear(atom()) :: :ok
  def clear(cache), do: GenServer.call(cache, :clear)

  defp now(cache) do
    [{@clock, now}] = :ets.lookup(cache, @clock)
    now.()
  end

  @impl true
  def init({name, max_size, max_age, now}) do
    table = :ets.new(name, [:set, :public, :named_table, read_concurrency: true])
    :ets.insert(table, {@clock, now})
    # Recency: {tick, key}, oldest first. Only this process touches it.
    order = :ets.new(:order, [:ordered_set, :private])
    {:ok, %{table: table, order: order, max_size: max_size, max_age: max_age, now: now}}
  end

  @impl true
  def handle_call({:put, _key, _value}, _from, %{max_size: 0} = state), do: {:reply, :ok, state}

  def handle_call({:put, key, value}, _from, state) do
    forget(state, key)

    if :ets.info(state.order, :size) >= state.max_size do
      forget(state, :ets.lookup_element(state.order, :ets.first(state.order), 2))
    end

    expires_at = if state.max_age == :infinity, do: :infinity, else: state.now.() + state.max_age
    tick = tick()
    :ets.insert(state.table, {key, value, expires_at, tick})
    :ets.insert(state.order, {tick, key})
    {:reply, :ok, state}
  end

  def handle_call(:size, _from, state), do: {:reply, :ets.info(state.order, :size), state}

  def handle_call(:clear, _from, state) do
    :ets.delete_all_objects(state.order)
    :ets.match_delete(state.table, {:_, :_, :_, :_})
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:touch, key}, state) do
    case :ets.lookup(state.table, key) do
      [{^key, _value, _expires_at, old}] ->
        tick = tick()
        :ets.delete(state.order, old)
        :ets.insert(state.order, {tick, key})
        :ets.update_element(state.table, key, {4, tick})

      [] ->
        :ok
    end

    {:noreply, state}
  end

  # Only the entry the caller saw expire: one stored since then is left alone.
  def handle_cast({:expire, key, expires_at}, state) do
    case :ets.lookup(state.table, key) do
      [{^key, _value, ^expires_at, _tick}] -> forget(state, key)
      _ -> :ok
    end

    {:noreply, state}
  end

  defp forget(state, key) do
    case :ets.lookup(state.table, key) do
      [{^key, _value, _expires_at, tick}] ->
        :ets.delete(state.order, tick)
        :ets.delete(state.table, key)

      [] ->
        :ok
    end
  end

  defp tick, do: :erlang.unique_integer([:monotonic, :positive])
end

defmodule DetoxifySh.KeyStore do
  @moduledoc false
  # Keeps the publishable keys that clients' key functions fetched. A client is plain data and
  # is often made anew for each call, so a fetched key cannot live in it; it lives here, under
  # an id the client derives from its address and its function.
  #
  # The function runs in the process that needed the key, never in this one: a slow fetch then
  # holds up only the callers waiting for that key, and what the function raises is raised
  # where the caller can see it. This process only decides who fetches. The first caller to
  # find no key is told to fetch; callers arriving meanwhile wait for that fetch and get its
  # outcome, whatever it was. A failed fetch leaves nothing behind, so the next call asks again.
  use GenServer

  # More ids than this means functions that differ on every call (a closure over a session,
  # say). The key fetched longest ago goes first, so the store cannot grow without end.
  @max_keys 1000

  @type outcome ::
          {:ok, String.t()}
          | {:error, term()}
          | {:raise, :error | :exit | :throw, term(), Exception.stacktrace()}

  def child_spec(options) do
    %{
      id: {__MODULE__, Keyword.fetch!(options, :name)},
      start: {__MODULE__, :start_link, [options]}
    }
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    name = Keyword.fetch!(options, :name)
    GenServer.start_link(__MODULE__, Keyword.get(options, :max_keys, @max_keys), name: name)
  end

  @doc """
  The key kept for `id`, fetched with `fetch` if there is none or if the one kept is `stale`
  (the key the caller has just seen refused as expired; `nil` when it has none).

  `fetch` returns `{:ok, key}` or `{:error, reason}`. An error is returned to this caller and
  to every caller that waited for the same fetch; what `fetch` raises is raised in each.

  A store that is not running keeps nothing: the caller fetches for itself.
  """
  @spec fetch(GenServer.server(), term(), (-> {:ok, String.t()} | {:error, term()}), term()) ::
          {:ok, String.t()} | {:error, term()}
  def fetch(store \\ __MODULE__, id, fetch, stale) when is_function(fetch, 0) do
    case acquire(store, id, stale) do
      {:ok, key} ->
        {:ok, key}

      :fetch ->
        outcome = run(fetch)
        settle(store, id, outcome)
        deliver(outcome)

      # The caller that was fetching died before it finished: start over, and perhaps fetch.
      :retry ->
        fetch(store, id, fetch, stale)

      outcome ->
        deliver(outcome)
    end
  end

  @doc "Forgets every key. Fetches in flight are left to finish."
  @spec clear(GenServer.server()) :: :ok
  def clear(store \\ __MODULE__), do: GenServer.call(store, :clear)

  # A fetch can take as long as the caller's function takes, so waiting for one has no timeout
  # of its own; the fetching process is monitored instead.
  defp acquire(store, id, stale) do
    GenServer.call(store, {:acquire, id, stale}, :infinity)
  catch
    :exit, _ -> :fetch
  end

  defp settle(store, id, outcome) do
    GenServer.call(store, {:settle, id, outcome}, :infinity)
  catch
    :exit, _ -> :ok
  end

  defp run(fetch) do
    case fetch.() do
      {:ok, key} when is_binary(key) -> {:ok, key}
      {:error, reason} -> {:error, reason}
    end
  catch
    kind, reason -> {:raise, kind, reason, __STACKTRACE__}
  end

  defp deliver({:raise, kind, reason, stacktrace}), do: :erlang.raise(kind, reason, stacktrace)
  defp deliver(outcome), do: outcome

  # State: id => {:key, key, tick} | {:fetching, pid, monitor, waiters}.
  @impl true
  def init(max_keys), do: {:ok, %{keys: %{}, max_keys: max_keys}}

  @impl true
  def handle_call({:acquire, id, stale}, {pid, _tag} = from, state) do
    case state.keys do
      %{^id => {:key, key, _tick}} when key != stale ->
        {:reply, {:ok, key}, state}

      %{^id => {:fetching, fetcher, monitor, waiters}} ->
        {:noreply, put(state, id, {:fetching, fetcher, monitor, [from | waiters]})}

      _ ->
        {:reply, :fetch, put(state, id, {:fetching, pid, Process.monitor(pid), []})}
    end
  end

  def handle_call({:settle, id, outcome}, {pid, _tag}, state) do
    case state.keys do
      %{^id => {:fetching, ^pid, monitor, waiters}} ->
        Process.demonitor(monitor, [:flush])
        for waiter <- waiters, do: GenServer.reply(waiter, outcome)

        case outcome do
          {:ok, key} -> {:reply, :ok, state |> put(id, {:key, key, tick()}) |> trim()}
          _ -> {:reply, :ok, %{state | keys: Map.delete(state.keys, id)}}
        end

      # Cleared, or not this caller's fetch: nothing to record.
      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call(:clear, _from, state) do
    keys = Map.filter(state.keys, fn {_id, entry} -> elem(entry, 0) == :fetching end)
    {:reply, :ok, %{state | keys: keys}}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.keys, &match?({_id, {:fetching, _pid, ^monitor, _waiters}}, &1)) do
      {id, {:fetching, _pid, _monitor, waiters}} ->
        for waiter <- waiters, do: GenServer.reply(waiter, :retry)
        {:noreply, %{state | keys: Map.delete(state.keys, id)}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp put(state, id, entry), do: %{state | keys: Map.put(state.keys, id, entry)}

  defp trim(state) do
    kept = for {id, {:key, _key, tick}} <- state.keys, do: {tick, id}

    if length(kept) > state.max_keys do
      {_tick, oldest} = Enum.min(kept)
      %{state | keys: Map.delete(state.keys, oldest)}
    else
      state
    end
  end

  defp tick, do: :erlang.unique_integer([:monotonic, :positive])
end

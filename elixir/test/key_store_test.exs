defmodule DetoxifySh.KeyStoreTest do
  use ExUnit.Case, async: true

  alias DetoxifySh.KeyStore

  defp start(options \\ []) do
    name = :"key_store_#{System.unique_integer([:positive])}"
    start_supervised!({KeyStore, Keyword.put(options, :name, name)})
    name
  end

  # A fetch that counts its calls and returns what `answer` makes of the count.
  defp counting(answer) do
    calls = :counters.new(1, [])

    {fn ->
       :counters.add(calls, 1, 1)
       answer.(:counters.get(calls, 1))
     end, fn -> :counters.get(calls, 1) end}
  end

  test "fetches a key once and keeps it" do
    store = start()
    {fetch, calls} = counting(&{:ok, "dtxp_#{&1}"})

    assert KeyStore.fetch(store, :a, fetch, nil) == {:ok, "dtxp_1"}
    assert KeyStore.fetch(store, :a, fetch, nil) == {:ok, "dtxp_1"}
    assert calls.() == 1
  end

  test "keeps each id's key apart" do
    store = start()
    assert KeyStore.fetch(store, :a, fn -> {:ok, "dtxp_a"} end, nil) == {:ok, "dtxp_a"}
    assert KeyStore.fetch(store, :b, fn -> {:ok, "dtxp_b"} end, nil) == {:ok, "dtxp_b"}
    assert KeyStore.fetch(store, :a, fn -> {:ok, "dtxp_other"} end, nil) == {:ok, "dtxp_a"}
  end

  test "replaces the key a caller found stale, and only that one" do
    store = start()
    {fetch, calls} = counting(&{:ok, "dtxp_#{&1}"})

    assert KeyStore.fetch(store, :a, fetch, nil) == {:ok, "dtxp_1"}
    assert KeyStore.fetch(store, :a, fetch, "dtxp_1") == {:ok, "dtxp_2"}
    # A caller that still holds the first key gets the one already fetched to replace it.
    assert KeyStore.fetch(store, :a, fetch, "dtxp_1") == {:ok, "dtxp_2"}
    assert calls.() == 2
  end

  test "callers arriving during a fetch wait for it and share its key" do
    store = start()
    test = self()

    fetch = fn ->
      send(test, {:fetching, self()})

      receive do
        :go -> {:ok, "dtxp_shared"}
      end
    end

    tasks = for _ <- 1..3, do: Task.async(fn -> KeyStore.fetch(store, :a, fetch, nil) end)
    assert_receive {:fetching, fetcher}
    # Until the fetch is let go, nobody else may start one.
    refute_receive {:fetching, _}, 50
    send(fetcher, :go)

    assert Task.await_many(tasks) == List.duplicate({:ok, "dtxp_shared"}, 3)
  end

  test "an error goes to every caller of that fetch and is not kept" do
    store = start()
    test = self()

    failing = fn ->
      send(test, {:fetching, self()})

      receive do
        :go -> {:error, :refused}
      end
    end

    tasks = for _ <- 1..2, do: Task.async(fn -> KeyStore.fetch(store, :a, failing, nil) end)
    assert_receive {:fetching, fetcher}
    refute_receive {:fetching, _}, 50
    send(fetcher, :go)
    assert Task.await_many(tasks) == [{:error, :refused}, {:error, :refused}]

    assert KeyStore.fetch(store, :a, fn -> {:ok, "dtxp_next"} end, nil) == {:ok, "dtxp_next"}
  end

  test "what the fetch raises is raised in the caller, and is not kept" do
    store = start()

    assert_raise RuntimeError, "no", fn ->
      KeyStore.fetch(store, :a, fn -> raise "no" end, nil)
    end

    assert catch_throw(KeyStore.fetch(store, :a, fn -> throw(:no) end, nil)) == :no
    assert KeyStore.fetch(store, :a, fn -> {:ok, "dtxp_next"} end, nil) == {:ok, "dtxp_next"}
  end

  test "when the fetching process dies, a waiting caller fetches instead" do
    store = start()
    test = self()

    {doomed, monitor} =
      spawn_monitor(fn ->
        KeyStore.fetch(
          store,
          :a,
          fn ->
            send(test, :fetching)
            Process.sleep(:infinity)
          end,
          nil
        )
      end)

    assert_receive :fetching
    waiter = Task.async(fn -> KeyStore.fetch(store, :a, fn -> {:ok, "dtxp_mine"} end, nil) end)
    # Let the waiter queue behind the fetch before the fetch dies.
    Process.sleep(50)
    Process.exit(doomed, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^doomed, :killed}

    assert Task.await(waiter) == {:ok, "dtxp_mine"}
  end

  test "keeps no more than max_keys, the one fetched longest ago going first" do
    store = start(max_keys: 2)
    for id <- [:a, :b, :c], do: KeyStore.fetch(store, id, fn -> {:ok, "dtxp_#{id}"} end, nil)

    assert KeyStore.fetch(store, :b, fn -> {:ok, "dtxp_new"} end, nil) == {:ok, "dtxp_b"}
    assert KeyStore.fetch(store, :c, fn -> {:ok, "dtxp_new"} end, nil) == {:ok, "dtxp_c"}
    assert KeyStore.fetch(store, :a, fn -> {:ok, "dtxp_new"} end, nil) == {:ok, "dtxp_new"}
  end

  test "clear forgets every key" do
    store = start()
    KeyStore.fetch(store, :a, fn -> {:ok, "dtxp_1"} end, nil)
    KeyStore.clear(store)
    assert KeyStore.fetch(store, :a, fn -> {:ok, "dtxp_2"} end, nil) == {:ok, "dtxp_2"}
  end

  test "a store that is not running keeps nothing: each caller fetches for itself" do
    {fetch, calls} = counting(&{:ok, "dtxp_#{&1}"})
    assert KeyStore.fetch(:no_such_store, :a, fetch, nil) == {:ok, "dtxp_1"}
    assert KeyStore.fetch(:no_such_store, :a, fetch, nil) == {:ok, "dtxp_2"}
    assert calls.() == 2
  end

  test "the application starts the default store" do
    assert is_pid(Process.whereis(DetoxifySh.KeyStore))
  end
end

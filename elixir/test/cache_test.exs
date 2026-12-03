defmodule DetoxifySh.CacheTest do
  use ExUnit.Case, async: true

  alias DetoxifySh.Cache

  # A clock the test moves by hand, in milliseconds.
  defp clock do
    counter = :counters.new(1, [])
    {fn -> :counters.get(counter, 1) end, fn ms -> :counters.add(counter, 1, ms) end}
  end

  defp start(options) do
    name = :"cache_#{System.unique_integer([:positive])}"
    start_supervised!({Cache, Keyword.put(options, :name, name)})
    name
  end

  test "keeps a value and misses an unknown key" do
    cache = start([])
    assert Cache.get(cache, "a") == :miss
    Cache.put(cache, "a", 1)
    assert Cache.get(cache, "a") == {:ok, 1}
    assert Cache.size(cache) == 1
  end

  test "pushes out the least recently used, counting a read as a use" do
    cache = start(max_size: 2)
    Cache.put(cache, "a", 1)
    Cache.put(cache, "b", 2)
    assert Cache.get(cache, "a") == {:ok, 1}
    Cache.put(cache, "c", 3)

    assert Cache.get(cache, "b") == :miss
    assert Cache.get(cache, "a") == {:ok, 1}
    assert Cache.get(cache, "c") == {:ok, 3}
    assert Cache.size(cache) == 2
  end

  test "storing a key again replaces it without pushing anything out" do
    cache = start(max_size: 2)
    Cache.put(cache, "a", 1)
    Cache.put(cache, "b", 2)
    Cache.put(cache, "a", 3)
    assert Cache.get(cache, "a") == {:ok, 3}
    assert Cache.get(cache, "b") == {:ok, 2}
  end

  test "forgets a value max_age after it was stored, however often it was read" do
    {now, advance} = clock()
    cache = start(max_age: 1000, now: now)
    Cache.put(cache, "a", 1)
    advance.(600)
    assert Cache.get(cache, "a") == {:ok, 1}
    advance.(399)
    assert Cache.get(cache, "a") == {:ok, 1}
    advance.(1)
    assert Cache.get(cache, "a") == :miss
    assert Cache.size(cache) == 0
  end

  test "a value stored again lives from then" do
    {now, advance} = clock()
    cache = start(max_age: 1000, now: now)
    Cache.put(cache, "a", 1)
    advance.(900)
    Cache.put(cache, "a", 2)
    advance.(900)
    assert Cache.get(cache, "a") == {:ok, 2}
  end

  test "max_age :infinity keeps values until they are pushed out" do
    {now, advance} = clock()
    cache = start(max_age: :infinity, now: now)
    Cache.put(cache, "a", 1)
    advance.(:timer.hours(24 * 365))
    assert Cache.get(cache, "a") == {:ok, 1}
  end

  test "defaults to 1,000 values for six hours" do
    {now, advance} = clock()
    cache = start(now: now)
    for n <- 1..1001, do: Cache.put(cache, n, n)
    assert Cache.size(cache) == 1000
    assert Cache.get(cache, 1) == :miss
    advance.(:timer.hours(6) - 1)
    assert Cache.get(cache, 2) == {:ok, 2}
    advance.(1)
    assert Cache.get(cache, 2) == :miss
  end

  test "max_size 0 keeps nothing" do
    cache = start(max_size: 0)
    Cache.put(cache, "a", 1)
    assert Cache.get(cache, "a") == :miss
  end

  test "clear forgets everything" do
    cache = start([])
    Cache.put(cache, "a", 1)
    Cache.clear(cache)
    assert Cache.get(cache, "a") == :miss
    assert Cache.size(cache) == 0
  end

  test "a cache that is not running is a miss, and storing in it does nothing" do
    assert Cache.get(:no_such_cache, "a") == :miss
    assert Cache.put(:no_such_cache, "a", 1) == :ok
  end

  test "refuses bad options" do
    assert_raise ArgumentError, fn -> Cache.start_link(name: :bad, max_size: -1) end
    assert_raise ArgumentError, fn -> Cache.start_link(name: :bad, max_age: 0) end
    assert_raise ArgumentError, fn -> Cache.start_link(name: "bad") end
  end

  test "several caches can sit under one supervisor" do
    a = start([])
    b = start([])
    Cache.put(a, "x", 1)
    assert Cache.get(b, "x") == :miss
  end

  test "the application starts the default cache" do
    assert is_pid(Process.whereis(DetoxifySh.Cache))
  end
end

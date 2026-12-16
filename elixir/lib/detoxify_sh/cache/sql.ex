defmodule DetoxifySh.Cache.SQL do
  @moduledoc """
  Keeps results in a table of your PostgreSQL, MariaDB, MySQL or SQLite database, through an
  Ecto repo or a connection you already have:

      store = [repo: MyApp.Repo, dialect: :postgres]

      # Once; or put DetoxifySh.Cache.SQL.statements(store).create_table in a migration.
      :ok = DetoxifySh.Cache.SQL.create_table(store)

      DetoxifySh.new(cache: {DetoxifySh.Cache.SQL, store})

  This package does not depend on Ecto or a database driver; it calls yours.

  Options:

    * `:dialect` - required: `:postgres`, `:mysql` (MariaDB too) or `:sqlite`.
    * `:repo` - an Ecto repo, queried with `Ecto.Adapters.SQL.query/3`.
    * `:conn` - or a driver's own connection or pool, by name or pid: Postgrex for
      `:postgres`, MyXQL for `:mysql`, Exqlite for `:sqlite`. One of `:repo` and `:conn` is
      required.
    * `:driver` - the module whose `query(conn, sql, params)` is called, when it is none of
      those. It must answer `{:ok, %{rows: rows}}` or `{:error, reason}`, as they do.
    * `:table` - the table's name: letters, digits and underscores. Default
      `"detoxify_cache"`.
    * `:ttl_seconds` - how long a result is kept, in place of the client's six hours.

  The table is never created unasked. Rows past their time are never read; call
  `purge_expired/1` from a scheduled job to delete them. Times are the node's clock, in
  seconds since 1970, so nothing depends on the database's own.
  """
  @behaviour DetoxifySh.Cache.Store

  @default_table "detoxify_cache"

  @upsert %{
    postgres:
      "ON CONFLICT (cache_key) DO UPDATE SET cache_value = EXCLUDED.cache_value, expires_at = EXCLUDED.expires_at",
    mysql:
      "ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value), expires_at = VALUES(expires_at)",
    sqlite:
      "ON CONFLICT (cache_key) DO UPDATE SET cache_value = excluded.cache_value, expires_at = excluded.expires_at"
  }

  @drivers %{postgres: Postgrex, mysql: MyXQL, sqlite: Exqlite}

  @type statements :: %{
          create_table: String.t(),
          get: String.t(),
          set: String.t(),
          purge: String.t()
        }

  @doc false
  def default_table, do: @default_table

  @doc """
  The statements the store sends, for a migration or a look at what it does. Takes
  `:dialect` and `:table`. Values are `?` in order, or `$1`… for PostgreSQL.
  """
  @spec statements(keyword() | map()) :: statements()
  def statements(options) do
    dialect = options[:dialect]
    table = options[:table] || @default_table

    unless is_map_key(@upsert, dialect) do
      raise ArgumentError, ":dialect must be :postgres, :mysql or :sqlite"
    end

    # The name goes into the statement as written, so it may be nothing but a plain name.
    unless is_binary(table) and table =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/ do
      raise ArgumentError,
            ":table must be letters, digits and underscores, not starting with a digit"
    end

    %{
      create_table:
        "CREATE TABLE IF NOT EXISTS #{table} (cache_key VARCHAR(80) PRIMARY KEY, " <>
          "cache_value TEXT NOT NULL, expires_at BIGINT NOT NULL)",
      get:
        numbered(
          dialect,
          "SELECT cache_value FROM #{table} WHERE cache_key = ? AND expires_at > ?"
        ),
      set:
        numbered(
          dialect,
          "INSERT INTO #{table} (cache_key, cache_value, expires_at) VALUES (?, ?, ?) " <>
            @upsert[dialect]
        ),
      purge: numbered(dialect, "DELETE FROM #{table} WHERE expires_at <= ?")
    }
  end

  defp numbered(:postgres, sql) do
    sql
    |> String.split("?")
    |> Enum.with_index(fn part, index -> if index == 0, do: part, else: ["$#{index}", part] end)
    |> IO.iodata_to_binary()
  end

  defp numbered(_dialect, sql), do: sql

  @impl true
  def init(%{sql: _} = store), do: store

  def init(options) do
    options =
      Keyword.validate!(options, [:dialect, :repo, :conn, :driver, :table, :ttl_seconds, :now])

    sql = statements(options)
    ttl = options[:ttl_seconds]

    {driver, conn} =
      case {options[:repo], options[:conn]} do
        {nil, nil} -> raise ArgumentError, "DetoxifySh.Cache.SQL needs :repo or :conn"
        {repo, nil} -> {options[:driver] || Ecto.Adapters.SQL, repo}
        {nil, conn} -> {options[:driver] || @drivers[options[:dialect]], conn}
        _both -> raise ArgumentError, "DetoxifySh.Cache.SQL takes :repo or :conn, not both"
      end

    unless is_atom(driver) do
      raise ArgumentError, ":driver must be a module with query/3"
    end

    unless is_nil(ttl) or (is_integer(ttl) and ttl >= 1) do
      raise ArgumentError, ":ttl_seconds must be a whole number of seconds, 1 or more"
    end

    %{
      sql: sql,
      driver: driver,
      conn: conn,
      ttl_seconds: ttl,
      # Seconds since 1970. For tests; the default is the clock.
      now: options[:now] || fn -> System.os_time(:second) end
    }
  end

  @impl true
  def get(key, store) do
    case query(store, store.sql.get, [key, store.now.()]) do
      {:ok, %{rows: [[value] | _]}} when is_binary(value) -> {:ok, value}
      {:ok, %{rows: []}} -> :miss
      {:ok, other} -> {:error, {:unexpected_answer, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def set(key, value, ttl_seconds, store) do
    expires_at = store.now.() + (store.ttl_seconds || ttl_seconds)
    done(query(store, store.sql.set, [key, value, expires_at]))
  end

  @doc """
  Deletes the rows past their time. They are never read; this only saves space. Takes the
  store's options.
  """
  @spec purge_expired(keyword() | map()) :: :ok | {:error, term()}
  def purge_expired(options) do
    store = init(options)
    done(query(store, store.sql.purge, [store.now.()]))
  end

  @doc "Creates the table if it is not there. Never called for you. Takes the store's options."
  @spec create_table(keyword() | map()) :: :ok | {:error, term()}
  def create_table(options) do
    store = init(options)
    done(query(store, store.sql.create_table, []))
  end

  # Called through a variable, so that no driver need be there to compile this.
  defp query(%{driver: driver, conn: conn}, sql, params), do: driver.query(conn, sql, params)

  defp done({:ok, _}), do: :ok
  defp done({:error, reason}), do: {:error, reason}
  defp done(other), do: {:error, {:unexpected_answer, other}}
end

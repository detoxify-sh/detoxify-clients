defmodule DetoxifySh.StoreTest do
  # What conformance/cache.json asks of every client's pluggable cache. Not async: one test
  # changes the application's configuration.
  use ExUnit.Case, async: false

  alias DetoxifySh.Cache.{Redis, SQL, Store}

  @path Path.expand("../../conformance/cache.json", __DIR__)
  @external_resource @path
  @spec_file Jason.decode!(File.read!(@path))

  @key "dtx_unit_0123456789abcdef"
  @base "https://api.detoxify.sh"

  @scores %{
    "toxicity" => 0.9,
    "severe_toxicity" => 0.1,
    "obscene" => 0.8,
    "threat" => 0.01,
    "insult" => 0.7,
    "identity_attack" => 0.02
  }

  # Answers every request from the list given to client/2, the last repeating, and tells the
  # test about each request. Req calls its adapter in the calling process.
  defmodule FakeApi do
    def run(request) do
      [{status, body} | rest] = Process.get(FakeApi)
      if rest != [], do: Process.put(FakeApi, rest)
      send(self(), {:request, request})
      {request, Req.Response.new(status: status, body: body)}
    end
  end

  # A store in an Agent: key => {value, ttl_seconds}. `:get` and `:set` in its options replace
  # an operation, to make it fail.
  defmodule FakeStore do
    @behaviour DetoxifySh.Cache.Store

    @impl true
    def get(key, options) do
      if options[:get], do: options[:get].(key), else: read(options[:agent], key)
    end

    @impl true
    def set(key, value, ttl, options) do
      if options[:set] do
        options[:set].(key, value, ttl)
      else
        Agent.update(options[:agent], &Map.put(&1, key, {value, ttl}))
      end
    end

    def read(agent, key) do
      case Agent.get(agent, &Map.get(&1, key)) do
        {value, _ttl} -> {:ok, value}
        nil -> :miss
      end
    end
  end

  defmodule Hook do
    def heard(error, operation, to, tag), do: send(to, {tag, operation, error})
  end

  setup do
    DetoxifySh.Cache.clear(DetoxifySh.Cache)
    {:ok, agent} = Agent.start_link(fn -> %{} end)
    %{agent: agent}
  end

  defp ok(scores \\ @scores), do: {200, Jason.encode!(%{model: "detoxify", scores: scores})}

  defp client(responses, options) do
    Process.put(FakeApi, responses)

    DetoxifySh.new(
      [api_key: @key, req_options: [adapter: FakeApi], sleep: fn _ -> :ok end]
      |> Keyword.merge(options)
    )
  end

  defp requests do
    receive do
      {:request, request} -> [request | requests()]
    after
      0 -> []
    end
  end

  defp kept(agent), do: Agent.get(agent, & &1)

  defp hook do
    test = self()
    fn error, operation -> send(test, {:cache_error, operation, error}) end
  end

  defp result_of(%{"model" => model, "scores" => scores}) do
    %DetoxifySh.Result{
      model: model,
      scores:
        struct!(
          DetoxifySh.Scores,
          for({name, value} <- scores, do: {String.to_existing_atom(name), value / 1})
        )
    }
  end

  describe "the shared cache format" do
    test "has this client's constants" do
      assert Store.key_prefix() == @spec_file["keyPrefix"]
      assert Store.ttl_seconds() == @spec_file["ttlSeconds"]
      assert Store.default_timeout() == @spec_file["timeoutMs"]
      assert DetoxifySh.new().cache_timeout == @spec_file["timeoutMs"]
      assert SQL.default_table() == @spec_file["sql"]["table"]
    end

    test "derives every example key" do
      # An example without a model is a request that names none.
      for %{"baseUrl" => base_url, "text" => text, "key" => key} = example <- @spec_file["keys"] do
        assert Store.key(base_url, text, example["model"]) == key
        assert Store.key(base_url <> "//", text, example["model"]) == key
      end
    end

    test "has one key for no model and the default model named" do
      assert Store.key(@base, "hello") == Store.key(@base, "hello", "detoxify")
      refute Store.key(@base, "hello") == Store.key(@base, "hello", "textdetox")
    end

    test "writes every example result so that it is read back, with the scores it has in order" do
      for %{"result" => result} <- @spec_file["values"] do
        written = Store.encode(result_of(result))
        assert Jason.decode!(written) == result

        # Compact, and in the API's order: the fields are found one after another.
        names = Enum.filter(DetoxifySh.Scores.fields(), &Map.has_key?(result["scores"], "#{&1}"))
        assert written =~ Regex.compile!(Enum.map_join(names, ".*", &"\"#{&1}\":"))
        refute written =~ " "
      end
    end

    test "writes a result with one score as that score alone", %{agent: agent} do
      value = ~s({"model":"textdetox","scores":{"toxicity":0.9}})
      answer = {200, Jason.encode!(%{model: "textdetox", scores: %{toxicity: 0.9}})}
      client = client([answer], cache: {FakeStore, agent: agent})

      assert {:ok, result} = DetoxifySh.analyze(client, "hello", model: "textdetox")
      assert Store.encode(result) == value

      assert kept(agent) ==
               %{Store.key(@base, "hello", "textdetox") => {value, @spec_file["ttlSeconds"]}}
    end

    test "reads every example value", %{agent: agent} do
      for %{"value" => value, "result" => result} <- @spec_file["values"] do
        Agent.update(agent, &Map.put(&1, Store.key(@base, "hello"), {value, 1}))
        client = client([{500, ""}], cache: {FakeStore, agent: agent})
        assert DetoxifySh.analyze(client, "hello") == {:ok, result_of(result)}
        assert requests() == []
      end
    end

    test "writes a result as the first example value is written", %{agent: agent} do
      [%{"value" => value, "result" => result} | _] = @spec_file["values"]
      client = client([ok(result["scores"])], cache: {FakeStore, agent: agent})
      assert {:ok, _} = DetoxifySh.analyze(client, "hello")
      assert kept(agent) == %{Store.key(@base, "hello") => {value, @spec_file["ttlSeconds"]}}
    end

    test "reads every invalid value as a miss, and replaces it", %{agent: agent} do
      key = Store.key(@base, "hello")

      for invalid <- @spec_file["invalidValues"] do
        Agent.update(agent, &Map.put(&1, key, {invalid, 1}))
        client = client([ok()], cache: {FakeStore, agent: agent}, on_cache_error: hook())
        assert {:ok, result} = DetoxifySh.analyze(client, "hello")
        assert length(requests()) == 1
        assert {value, _ttl} = kept(agent)[key]
        assert value != invalid
        assert Store.encode(result) == value
        refute_received {:cache_error, _, _}
      end
    end
  end

  describe "a cache store" do
    test "is used in place of memory, and shared by clients", %{agent: agent} do
      store = {FakeStore, agent: agent}
      assert {:ok, first} = DetoxifySh.analyze(client([ok()], cache: store), "hello")
      assert {:ok, ^first} = DetoxifySh.analyze(client([ok()], cache: store), "hello")
      assert length(requests()) == 1
      assert DetoxifySh.Cache.size(DetoxifySh.Cache) == 0
      assert [{_value, 21_600}] = Map.values(kept(agent))
    end

    test "is taken from the application's configuration when the client names none", %{
      agent: agent
    } do
      Application.put_env(:detoxify_sh, :cache, {FakeStore, agent: agent})
      on_exit(fn -> Application.delete_env(:detoxify_sh, :cache) end)

      assert {:ok, _} = DetoxifySh.analyze(client([ok()], []), "hello")
      assert map_size(kept(agent)) == 1

      assert client([ok()], cache: false).cache == nil
      assert client([ok()], cache: true).cache == DetoxifySh.Cache
    end

    test "never holds the text", %{agent: agent} do
      text = "a secret someone wrote"
      DetoxifySh.analyze(client([ok()], cache: {FakeStore, agent: agent}), text)
      assert [{key, {value, _ttl}}] = Map.to_list(kept(agent))
      refute key =~ "secret"
      refute value =~ "secret"
    end

    test "keeps each address's results apart", %{agent: agent} do
      store = {FakeStore, agent: agent}
      DetoxifySh.analyze(client([ok()], cache: store), "hello")
      other = client([ok()], cache: store, base_url: "https://api.example.test")
      DetoxifySh.analyze(other, "hello")
      assert length(requests()) == 2
      assert map_size(kept(agent)) == 2
    end

    test "keeps each model's results under keys of their own, and no model's as the default's",
         %{agent: agent} do
      one = {200, Jason.encode!(%{model: "textdetox", scores: %{toxicity: 0.9}})}
      store = {FakeStore, agent: agent}
      base = "https://api.example.test"

      assert {:ok, %{model: "detoxify"}} =
               DetoxifySh.analyze(client([ok()], cache: store, base_url: base), "hello")

      client = client([one], cache: store, base_url: base)

      assert {:ok, %{model: "textdetox", scores: %DetoxifySh.Scores{toxicity: 0.9} = scores}} =
               DetoxifySh.analyze(client, "hello", model: "textdetox")

      assert scores.insult == nil

      # Each again: answered by the store, one entry each. The default model named is no
      # model named.
      assert {:ok, %{model: "detoxify"} = plain} = DetoxifySh.analyze(client, "hello")
      assert {:ok, ^plain} = DetoxifySh.analyze(client, "hello", model: "detoxify")

      assert {:ok, %{scores: ^scores}} =
               DetoxifySh.analyze(
                 client([one], cache: store, base_url: base, model: "textdetox"),
                 "hello"
               )

      assert for(request <- requests(), do: Jason.decode!(request.body)) ==
               [%{"text" => "hello"}, %{"text" => "hello", "model" => "textdetox"}]

      assert kept(agent) == %{
               Store.key(base, "hello") => {hd(@spec_file["values"])["value"], 21_600},
               Store.key(base, "hello", "textdetox") =>
                 {~s({"model":"textdetox","scores":{"toxicity":0.9}}), 21_600}
             }

      assert kept(agent) |> Map.keys() |> Enum.map(&String.slice(&1, 0, 12)) ==
               [@spec_file["keyPrefix"], @spec_file["keyPrefix"]]
    end

    test "keeps each segment of a long text under its own key", %{agent: agent} do
      text = String.duplicate("a", DetoxifySh.max_text_length()) <> "b"
      client = client([ok()], cache: {FakeStore, agent: agent})
      assert {:ok, [_, _]} = DetoxifySh.analyze_segments(client, text)
      assert Map.has_key?(kept(agent), Store.key(@base, "b"))
      assert map_size(kept(agent)) == 2
      assert {:ok, [_, _]} = DetoxifySh.analyze_segments(client, text)
      assert length(requests()) == 2
    end

    test "works in client mode, and never keeps a publishable key", %{agent: agent} do
      client =
        client([ok()],
          api_key: nil,
          publishable_key: "dtxp_unit",
          cache: {FakeStore, agent: agent}
        )

      assert client.mode == :client
      assert {:ok, _} = DetoxifySh.analyze(client, "hello")
      assert {:ok, _} = DetoxifySh.analyze(client, "hello")
      assert length(requests()) == 1
      assert [{_key, {value, _ttl}}] = Map.to_list(kept(agent))
      refute value =~ "dtxp_"

      minted = %{id: "pk_1", publishable_key: "dtxp_minted", expires_at: "2030-01-01T00:00:00Z"}
      server = client([{200, Jason.encode!(minted)}], cache: {FakeStore, agent: agent})
      assert {:ok, _} = DetoxifySh.create_publishable_key(server)
      assert map_size(kept(agent)) == 1
    end

    test "does not keep an error", %{agent: agent} do
      error = {500, Jason.encode!(%{error: %{code: "internal_error", message: "Message."}})}
      client = client([error, ok()], cache: {FakeStore, agent: agent})
      assert {:error, %DetoxifySh.ServiceUnavailableError{}} = DetoxifySh.analyze(client, "hello")
      assert kept(agent) == %{}
      assert {:ok, _} = DetoxifySh.analyze(client, "hello")
      assert map_size(kept(agent)) == 1
    end

    test "that fails in any way never fails a call, and is reported" do
      failures = [
        {fn -> {:error, :down} end, :down},
        {fn -> raise "broken" end, %RuntimeError{message: "broken"}},
        {fn -> exit(:gone) end, {:exit, :gone}},
        {fn -> throw(:ball) end, {:throw, :ball}},
        {fn -> GenServer.call(:no_such_process_here, :get) end, :exit}
      ]

      for {fail, heard} <- failures do
        store = {FakeStore, get: fn _ -> fail.() end, set: fn _, _, _ -> fail.() end}
        client = client([ok()], cache: store, on_cache_error: hook())
        assert {:ok, %DetoxifySh.Result{}} = DetoxifySh.analyze(client, "hello")
        assert length(requests()) == 1

        for operation <- [:get, :set] do
          assert_received {:cache_error, ^operation, error}

          case heard do
            :exit -> assert {:exit, {:noproc, _}} = error
            _ -> assert error == heard
          end
        end
      end
    end

    test "that fails is silent without a hook, and answers rubbish as a miss" do
      for rubbish <- [{:error, :down}, {:ok, 42}, nil, "text"] do
        store = {FakeStore, get: fn _ -> rubbish end, set: fn _, _, _ -> rubbish end}
        assert {:ok, _} = DetoxifySh.analyze(client([ok()], cache: store), "hello")
        assert length(requests()) == 1
      end
    end

    test "that never answers is given up on after the time limit" do
      test = self()

      hang = fn ->
        send(test, {:store, self()})
        Process.sleep(:infinity)
      end

      store = {FakeStore, get: fn _ -> hang.() end, set: fn _, _, _ -> hang.() end}
      client = client([ok()], cache: store, cache_timeout: 30, on_cache_error: hook())

      {microseconds, answer} = :timer.tc(fn -> DetoxifySh.analyze(client, "hello") end)
      assert {:ok, %DetoxifySh.Result{}} = answer
      assert microseconds < 1_000_000
      assert_received {:cache_error, :get, :timeout}
      assert_received {:cache_error, :set, :timeout}

      # Neither call is left running.
      for _ <- 1..2 do
        assert_received {:store, pid}
        refute Process.alive?(pid)
      end
    end

    test "whose error hook fails still never fails a call" do
      store =
        {FakeStore, get: fn _ -> {:error, :down} end, set: fn _, _, _ -> {:error, :down} end}

      for hook <- [
            fn _, _ -> raise "hook" end,
            fn _, _ -> throw(:hook) end,
            fn _, _ -> exit(:hook) end
          ] do
        client = client([ok()], cache: store, on_cache_error: hook)
        assert {:ok, %DetoxifySh.Result{}} = DetoxifySh.analyze(client, "hello")
      end
    end

    test "reports to a {module, function, arguments} hook" do
      store = {FakeStore, get: fn _ -> {:error, :down} end, set: fn _, _, _ -> :ok end}
      client = client([ok()], cache: store, on_cache_error: {Hook, :heard, [self(), :mine]})
      assert {:ok, _} = DetoxifySh.analyze(client, "hello")
      assert_received {:mine, :get, :down}
    end

    test "refuses a bad time limit, hook or store", %{agent: agent} do
      store = {FakeStore, agent: agent}
      assert_raise ArgumentError, fn -> DetoxifySh.new(cache: store, cache_timeout: 0) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(cache: store, cache_timeout: 1.5) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(on_cache_error: fn _ -> :ok end) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(cache: {String, []}) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(cache: {NoSuchModule, []}) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(cache: {"redis", []}) end
    end
  end

  # Redix's shape: command(conn, [..]) answering {:ok, value}. The connection is an Agent.
  defmodule FakeRedix do
    def command(conn, ["GET", key] = command) do
      Agent.update(conn, &Map.update(&1, :commands, [command], fn all -> all ++ [command] end))
      {:ok, Agent.get(conn, &Map.get(&1, key))}
    end

    def command(conn, ["SET", key, value, "EX", _seconds] = command) do
      Agent.update(conn, fn state ->
        state
        |> Map.update(:commands, [command], fn all -> all ++ [command] end)
        |> Map.put(key, value)
      end)

      {:ok, "OK"}
    end
  end

  defmodule DownRedix do
    def command(_conn, _command), do: {:error, %RuntimeError{message: "closed"}}
  end

  describe "DetoxifySh.Cache.Redis" do
    test "reads with GET and writes with SET … EX", %{agent: agent} do
      store = Redis.init(conn: agent, module: FakeRedix)
      assert Redis.get("k", store) == :miss
      assert Redis.set("k", "v", 21_600, store) == :ok
      assert Redis.get("k", store) == {:ok, "v"}

      assert kept(agent).commands == [
               ["GET", "k"],
               ["SET", "k", "v", "EX", "21600"],
               ["GET", "k"]
             ]
    end

    test "uses its own lifetime when given one", %{agent: agent} do
      store = Redis.init(conn: agent, module: FakeRedix, ttl_seconds: 60)
      Redis.set("k", "v", 21_600, store)
      assert kept(agent).commands == [["SET", "k", "v", "EX", "60"]]
    end

    test "answers the connection's errors as errors" do
      store = Redis.init(conn: :none, module: DownRedix)
      assert {:error, %RuntimeError{}} = Redis.get("k", store)
      assert {:error, %RuntimeError{}} = Redis.set("k", "v", 1, store)
    end

    test "serves a client", %{agent: agent} do
      store = {Redis, conn: agent, module: FakeRedix}
      assert {:ok, first} = DetoxifySh.analyze(client([ok()], cache: store), "hello")
      assert {:ok, ^first} = DetoxifySh.analyze(client([ok()], cache: store), "hello")
      assert length(requests()) == 1
    end

    test "refuses no connection, a bad lifetime and an unknown option" do
      assert_raise ArgumentError, fn -> DetoxifySh.new(cache: {Redis, []}) end

      assert_raise ArgumentError, fn ->
        DetoxifySh.new(cache: {Redis, conn: :c, ttl_seconds: 0})
      end

      assert_raise ArgumentError, fn -> DetoxifySh.new(cache: {Redis, conn: :c, ttl: 5}) end
    end
  end

  # The shape Postgrex, MyXQL, Exqlite and Ecto.Adapters.SQL share: query(conn, sql, params)
  # answering {:ok, %{rows: rows}}. Tells the connection (a pid) what it was asked.
  defmodule FakeDriver do
    def query(conn, sql, params) do
      send(conn, {:query, sql, params})

      case Process.get(:rows) do
        nil -> {:ok, %{rows: [], num_rows: 0}}
        rows -> {:ok, %{rows: rows}}
      end
    end
  end

  defmodule DownDriver do
    def query(_conn, _sql, _params), do: {:error, %RuntimeError{message: "closed"}}
  end

  describe "DetoxifySh.Cache.SQL" do
    @sql @spec_file["sql"]

    defp expected(template, dialect, table) do
      sql = String.replace(template, "{table}", table)

      if dialect == "postgres" do
        sql
        |> String.split("?")
        |> Enum.with_index()
        |> Enum.map_join(fn {part, index} ->
          if index == 0, do: part, else: "$#{index}#{part}"
        end)
      else
        sql
      end
    end

    test "sends the shared statements, for every dialect" do
      for dialect <- @sql["dialects"], table <- [nil, "my_cache_2"] do
        options = [dialect: String.to_atom(dialect)] ++ if(table, do: [table: table], else: [])
        name = table || @sql["table"]

        assert SQL.statements(options) == %{
                 create_table: expected(@sql["createTable"], dialect, name),
                 get: expected(@sql["get"], dialect, name),
                 set: expected(@sql["set"][dialect], dialect, name),
                 purge: expected(@sql["purge"], dialect, name)
               }
      end

      assert SQL.statements(dialect: :postgres).get =~ "cache_key = $1 AND expires_at > $2"
      assert SQL.statements(dialect: :postgres).set =~ "VALUES ($1, $2, $3)"
      assert SQL.statements(dialect: :mysql).set =~ "VALUES (?, ?, ?)"
    end

    test "refuses a table that is not a plain name, and a dialect it does not know" do
      for table <- ["", "1table", "my-table", "a.b", "a b", "t; DROP TABLE x", "t\n", "tablé", :t] do
        assert_raise ArgumentError, fn -> SQL.statements(dialect: :postgres, table: table) end

        assert_raise ArgumentError, fn ->
          DetoxifySh.new(cache: {SQL, conn: self(), dialect: :postgres, table: table})
        end
      end

      assert_raise ArgumentError, fn -> SQL.statements(dialect: :oracle) end
      assert_raise ArgumentError, fn -> SQL.statements([]) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(cache: {SQL, conn: self()}) end
    end

    test "refuses no connection, two of them, a bad lifetime and an unknown option" do
      for options <- [
            [dialect: :sqlite],
            [dialect: :sqlite, conn: self(), repo: Some.Repo],
            [dialect: :sqlite, conn: self(), ttl_seconds: 0],
            [dialect: :sqlite, conn: self(), dialekt: :x]
          ] do
        assert_raise ArgumentError, fn -> DetoxifySh.new(cache: {SQL, options}) end
      end
    end

    test "chooses the driver by dialect, and Ecto for a repo" do
      assert SQL.init(dialect: :postgres, conn: self()).driver == Postgrex
      assert SQL.init(dialect: :mysql, conn: self()).driver == MyXQL
      assert SQL.init(dialect: :sqlite, conn: self()).driver == Exqlite

      assert %{driver: Ecto.Adapters.SQL, conn: Some.Repo} =
               SQL.init(dialect: :mysql, repo: Some.Repo)

      assert SQL.init(dialect: :mysql, repo: Some.Repo, driver: FakeDriver).driver == FakeDriver
    end

    test "binds key and now to read; key, value and the expiry to write" do
      options = [dialect: :postgres, conn: self(), driver: FakeDriver, now: fn -> 1_000 end]
      store = SQL.init(options)
      sql = SQL.statements(options)

      assert SQL.get("k", store) == :miss
      assert_received {:query, sql_get, ["k", 1_000]}
      assert sql_get == sql.get

      Process.put(:rows, [["v"]])
      assert SQL.get("k", store) == {:ok, "v"}
      Process.put(:rows, [[nil]])
      assert {:error, _} = SQL.get("k", store)
      Process.delete(:rows)
      assert_received {:query, ^sql_get, ["k", 1_000]}
      assert_received {:query, ^sql_get, ["k", 1_000]}

      assert SQL.set("k", "v", 21_600, store) == :ok
      assert_received {:query, sql_set, ["k", "v", 22_600]}
      assert sql_set == sql.set

      assert SQL.set("k", "v", 21_600, SQL.init(options ++ [ttl_seconds: 60])) == :ok
      assert_received {:query, _, ["k", "v", 1_060]}

      assert SQL.purge_expired(options) == :ok
      assert_received {:query, sql_purge, [1_000]}
      assert sql_purge == sql.purge

      # Only when asked.
      refute_received {:query, _, _}
      assert SQL.create_table(options) == :ok
      assert_received {:query, sql_create, []}
      assert sql_create == sql.create_table
    end

    test "answers the connection's errors as errors" do
      options = [dialect: :mysql, repo: Some.Repo, driver: DownDriver]
      store = SQL.init(options)
      assert {:error, %RuntimeError{}} = SQL.get("k", store)
      assert {:error, %RuntimeError{}} = SQL.set("k", "v", 1, store)
      assert {:error, %RuntimeError{}} = SQL.purge_expired(options)
      assert {:error, %RuntimeError{}} = SQL.create_table(options)
    end

    test "a driver that is not there is a miss, reported" do
      store = {SQL, dialect: :postgres, conn: self(), driver: No.Such.Driver}
      client = client([ok()], cache: store, on_cache_error: hook())
      assert {:ok, _} = DetoxifySh.analyze(client, "hello")
      assert_received {:cache_error, :get, %UndefinedFunctionError{}}
      assert_received {:cache_error, :set, %UndefinedFunctionError{}}
    end
  end

  describe "against real stores" do
    defmodule Repo do
      use Ecto.Repo, otp_app: :detoxify_sh, adapter: Ecto.Adapters.Postgres
    end

    defp random, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    # host, port, user, password and database of a postgres:// or mysql:// address.
    defp connection(url) do
      uri = URI.parse(url)
      [user | password] = String.split(uri.userinfo || "", ":", parts: 2)

      [hostname: uri.host, database: String.trim_leading(uri.path || "", "/")] ++
        if(uri.port, do: [port: uri.port], else: []) ++
        if(user != "", do: [username: URI.decode(user)], else: []) ++
        if(password != [], do: [password: URI.decode(hd(password))], else: [])
    end

    # A result fetched once and then read by a second client; an expired row is not read,
    # and purging removes it.
    defp exercise_sql(options, count) do
      table = "detoxify_cache_test_#{random()}"
      options = options ++ [table: table]
      store = {SQL, options}
      {SQL, state} = Store.new!(store)

      assert :ok = SQL.create_table(options)

      try do
        # Asked again, it leaves the table as it is.
        assert :ok = SQL.create_table(options)
        text = "sql #{random()}"
        failed = fn error, operation -> flunk("cache #{operation} failed: #{inspect(error)}") end

        assert {:ok, first} =
                 DetoxifySh.analyze(client([ok()], cache: store, on_cache_error: failed), text)

        assert {:ok, ^first} =
                 DetoxifySh.analyze(
                   client([{500, ""}], cache: store, on_cache_error: failed),
                   text
                 )

        assert length(requests()) == 1

        key = Store.key(@base, text)
        assert {:ok, value} = SQL.get(key, state)
        assert value == Store.encode(first)
        assert :ok = SQL.set(key, "again", 60, state)
        assert {:ok, "again"} = SQL.get(key, state)
        assert count.(table) == 1

        # A row past its time is not read, and is purged; one still good is left.
        past = SQL.init(options ++ [now: fn -> System.os_time(:second) - 100 end])
        assert :ok = SQL.set("old", "v", 60, past)
        assert :miss = SQL.get("old", state)
        assert count.(table) == 2
        assert :ok = SQL.purge_expired(options)
        assert count.(table) == 1
        assert {:ok, "again"} = SQL.get(key, state)
      after
        {:ok, _} = state.driver.query(state.conn, "DROP TABLE #{table}", [])
      end
    end

    @tag :redis
    test "Redis (Redix)" do
      {:ok, conn} = Redix.start_link(System.fetch_env!("DETOXIFY_TEST_REDIS_URL"))
      store = {Redis, conn: conn, ttl_seconds: 60}
      text = "redis #{random()}"
      key = Store.key(@base, text)
      failed = fn error, operation -> flunk("cache #{operation} failed: #{inspect(error)}") end

      try do
        assert {:ok, first} =
                 DetoxifySh.analyze(client([ok()], cache: store, on_cache_error: failed), text)

        assert {:ok, ^first} =
                 DetoxifySh.analyze(
                   client([{500, ""}], cache: store, on_cache_error: failed),
                   text
                 )

        assert length(requests()) == 1
        assert Redix.command!(conn, ["GET", key]) == Store.encode(first)
        assert Redix.command!(conn, ["TTL", key]) in 1..60
      after
        Redix.command!(conn, ["DEL", key])
      end
    end

    @tag :postgres
    test "PostgreSQL (Postgrex)" do
      {:ok, conn} =
        Postgrex.start_link(connection(System.fetch_env!("DETOXIFY_TEST_POSTGRES_URL")))

      exercise_sql([dialect: :postgres, conn: conn], fn table ->
        %{rows: [[count]]} = Postgrex.query!(conn, "SELECT count(*) FROM #{table}", [])
        count
      end)
    end

    @tag :postgres
    test "PostgreSQL (an Ecto repo)" do
      url = System.fetch_env!("DETOXIFY_TEST_POSTGRES_URL")
      start_supervised!({Repo, url: url, pool_size: 2, log: false})

      exercise_sql([dialect: :postgres, repo: Repo], fn table ->
        %{rows: [[count]]} = Ecto.Adapters.SQL.query!(Repo, "SELECT count(*) FROM #{table}", [])
        count
      end)
    end

    @tag :mysql
    test "MariaDB or MySQL (MyXQL)" do
      {:ok, conn} = MyXQL.start_link(connection(System.fetch_env!("DETOXIFY_TEST_MYSQL_URL")))

      exercise_sql([dialect: :mysql, conn: conn], fn table ->
        %{rows: [[count]]} = MyXQL.query!(conn, "SELECT count(*) FROM #{table}", [])
        count
      end)
    end

    test "SQLite (Exqlite)" do
      path = Path.join(System.tmp_dir!(), "detoxify_cache_test_#{random()}.db")
      on_exit(fn -> File.rm(path) end)
      {:ok, conn} = Exqlite.start_link(database: path)

      exercise_sql([dialect: :sqlite, conn: conn], fn table ->
        {:ok, %{rows: [[count]]}} = Exqlite.query(conn, "SELECT count(*) FROM #{table}", [])
        count
      end)
    end
  end
end

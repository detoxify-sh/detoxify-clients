# frozen_string_literal: true

require_relative "test_store"
require "securerandom"

# The adapters against stand-ins for each shape of driver they take.
class TestRedisStore < Minitest::Test
  # The `redis` gem's shape.
  class MethodsRedis
    attr_reader :commands

    def initialize = @commands = []

    def get(key)
      @commands << [:get, key]
      "kept"
    end

    def set(key, value, ex:)
      @commands << [:set, key, value, ex]
      "OK"
    end
  end

  # The `redis-client` gem's shape.
  class CallRedis
    attr_reader :commands

    def initialize = @commands = []

    def call(*command)
      @commands << command
      command.first == "GET" ? "kept" : "OK"
    end
  end

  Pool = Struct.new(:connection, :checkouts) do
    def with
      self.checkouts += 1
      yield connection
    end
  end

  def test_sends_get_and_set_with_ex_to_a_redis_gem_client
    redis = MethodsRedis.new
    store = DetoxifySh::RedisStore.new(redis)

    assert_equal "kept", store.get("k")
    assert_nil store.set("k", "v", 21_600)
    assert_equal [[:get, "k"], [:set, "k", "v", 21_600]], redis.commands
  end

  def test_sends_commands_to_a_redis_client_one
    redis = CallRedis.new
    store = DetoxifySh::RedisStore.new(redis)

    assert_equal "kept", store.get("k")
    store.set("k", "v", 21_600)
    assert_equal [%w[GET k], ["SET", "k", "v", "EX", 21_600]], redis.commands
  end

  def test_takes_a_connection_from_a_pool_for_each_call
    [MethodsRedis.new, CallRedis.new].each do |redis|
      pool = Pool.new(redis, 0)
      store = DetoxifySh::RedisStore.new(pool)
      store.get("k")
      store.set("k", "v", 60)

      assert_equal 2, pool.checkouts
      assert_equal 2, redis.commands.size
    end
  end

  def test_its_own_lifetime_replaces_the_clients
    redis = MethodsRedis.new
    DetoxifySh::RedisStore.new(redis, ttl_seconds: 60).set("k", "v", 21_600)

    assert_equal [[:set, "k", "v", 60]], redis.commands
  end

  def test_refuses_what_is_not_a_redis_client_and_a_lifetime_that_makes_no_sense
    assert_raises(ArgumentError) { DetoxifySh::RedisStore.new(Object.new) }
    assert_raises(ArgumentError) { DetoxifySh::RedisStore.new(nil) }
    [0, -5, 1.5, "60"].each do |ttl|
      assert_raises(ArgumentError) { DetoxifySh::RedisStore.new(MethodsRedis.new, ttl_seconds: ttl) }
    end
  end

  def test_is_a_store
    assert DetoxifySh::Store.store?(DetoxifySh::RedisStore.new(MethodsRedis.new))
  end
end

class TestSqlStore < Minitest::Test
  SQL = CACHE["sql"]

  # The shared statement, as a driver of this dialect is sent it.
  def expected(statement, dialect, table = SQL["table"])
    sql = statement.is_a?(Hash) ? statement.fetch(dialect) : statement
    index = 0
    sql = sql.gsub("?") { "$#{index += 1}" } if dialect == "postgres"
    sql.gsub("{table}", table)
  end

  def test_sends_exactly_the_shared_statements
    assert_equal SQL["dialects"], DetoxifySh::SqlStore::DIALECTS.map(&:to_s)
    assert_equal SQL["table"], DetoxifySh::SqlStore::DEFAULT_TABLE
    SQL["dialects"].each do |dialect|
      [[{}, SQL["table"]], [{ table: "my_Cache_2" }, "my_Cache_2"]].each do |options, table|
        statements = DetoxifySh::SqlStore.statements(dialect: dialect, **options)

        assert_equal expected(SQL["createTable"], dialect, table), statements.create_table
        assert_equal expected(SQL["get"], dialect, table), statements.get
        assert_equal expected(SQL["set"], dialect, table), statements.set
        assert_equal expected(SQL["purge"], dialect, table), statements.purge
      end
    end
  end

  def test_refuses_a_table_that_is_not_a_plain_name_and_a_dialect_it_does_not_know
    ["", "1cache", "cache-table", "cache table", "public.cache", "cache;drop table users", "cache\"", "caché",
     "cache\nx", nil, :detoxify_cache].each do |table|
      assert_raises(ArgumentError, table.inspect) { DetoxifySh::SqlStore.statements(dialect: :postgres, table: table) }
      assert_raises(ArgumentError, table.inspect) do
        DetoxifySh::SqlStore.new(PgConnection.new, dialect: :postgres, table: table)
      end
    end
    [:oracle, "", nil].each do |dialect|
      assert_raises(ArgumentError) { DetoxifySh::SqlStore.new(PgConnection.new, dialect: dialect) }
    end
    assert_raises(ArgumentError) { DetoxifySh::SqlStore.new(Object.new, dialect: :sqlite) }
    assert_raises(ArgumentError) { DetoxifySh::SqlStore.new(PgConnection.new, dialect: :postgres, ttl_seconds: 0) }
  end

  # The shape of `pg`: exec_params, rows as hashes.
  class PgConnection
    attr_reader :sent

    def initialize(rows = []) = (@rows = rows) && (@sent = [])

    def exec_params(sql, values)
      @sent << [sql, values]
      @rows
    end
  end

  # The shape of `sqlite3`: execute, rows as arrays.
  class SqliteDatabase
    attr_reader :sent

    def initialize(rows = []) = (@rows = rows) && (@sent = [])

    def execute(sql, values)
      @sent << [sql, values]
      @rows
    end

    def prepare(*) = raise("sqlite3 has prepare too, and it must not be chosen")
  end

  # The shape of `mysql2`: prepare, then execute with the values, and a statement to close.
  class MysqlClient
    attr_reader :sent, :open

    def initialize(rows = []) = (@rows = rows) && (@sent = []) && (@open = 0)

    def prepare(sql)
      @open += 1
      client = self
      rows = @rows
      Object.new.tap do |statement|
        statement.define_singleton_method(:execute) do |*values|
          client.sent << [sql, values]
          raise "refused" if sql.include?("refuse_me")

          sql.start_with?("SELECT") ? rows : nil
        end
        statement.define_singleton_method(:close) { client.closed }
      end
    end

    def closed = @open -= 1
  end

  DRIVERS = { "postgres" => PgConnection, "sqlite" => SqliteDatabase, "mysql" => MysqlClient }.freeze
  ROWS = { "postgres" => [{ "cache_value" => "kept" }], "sqlite" => [["kept"]], "mysql" => [{ "cache_value" => "kept" }] }.freeze

  def test_each_drivers_shape_is_sent_the_statements_and_the_values_in_order
    DRIVERS.each do |dialect, driver|
      database = driver.new(ROWS.fetch(dialect))
      store = DetoxifySh::SqlStore.new(database, dialect: dialect, now: -> { 1000 })

      assert_equal "kept", store.get("k")
      assert_nil store.set("k", "v", 60)
      assert_nil store.purge_expired
      assert_nil store.create_table
      assert_equal [
        [expected(SQL["get"], dialect), ["k", 1000]],
        [expected(SQL["set"], dialect), ["k", "v", 1060]],
        [expected(SQL["purge"], dialect), [1000]],
        [expected(SQL["createTable"], dialect), []]
      ], database.sent
      assert_equal store.statements, DetoxifySh::SqlStore.statements(dialect: dialect)
    end
  end

  def test_no_row_is_nothing_and_rows_may_be_keyed_by_symbol
    DRIVERS.each { |dialect, driver| assert_nil DetoxifySh::SqlStore.new(driver.new, dialect: dialect).get("k") }
    database = MysqlClient.new([{ cache_value: "kept" }])
    assert_equal "kept", DetoxifySh::SqlStore.new(database, dialect: :mysql).get("k")
    assert_nil DetoxifySh::SqlStore.new(PgConnection.new([{ "cache_value" => nil }]), dialect: :postgres).get("k")
  end

  def test_a_prepared_statement_is_closed_even_when_it_fails
    database = MysqlClient.new
    DetoxifySh::SqlStore.new(database, dialect: :mysql).get("k")
    assert_raises(RuntimeError) { DetoxifySh::SqlStore.new(database, dialect: :mysql, table: "refuse_me").get("k") }

    assert_equal 0, database.open
  end

  def test_its_own_lifetime_replaces_the_clients
    database = PgConnection.new
    DetoxifySh::SqlStore.new(database, dialect: :postgres, ttl_seconds: 60, now: -> { 1000 }).set("k", "v", 21_600)

    assert_equal ["k", "v", 1060], database.sent.first.last
  end

  def test_takes_a_connection_from_a_pool_or_from_something_to_call
    database = PgConnection.new([{ "cache_value" => "kept" }])
    pool = TestRedisStore::Pool.new(database, 0)
    assert_equal "kept", DetoxifySh::SqlStore.new(pool, dialect: :postgres).get("k")
    assert_equal 1, pool.checkouts

    lends = 0
    lender = lambda do |&use|
      lends += 1
      use.call(database)
    end
    assert_equal "kept", DetoxifySh::SqlStore.new(lender, dialect: :postgres).get("k")
    assert_equal 1, lends
  end

  def test_the_clock_is_seconds_since_1970
    database = PgConnection.new
    DetoxifySh::SqlStore.new(database, dialect: :postgres).purge_expired

    assert_kind_of Integer, database.sent.first.last.first
    assert_in_delta Time.now.to_i, database.sent.first.last.first, 5
  end
end

# The adapters against the real thing. Each needs its driver, and all but SQLite a variable
# naming a server.
class TestRealStores < Minitest::Test
  include StoreTesting

  # Whether the driver is there: not every machine can build every one.
  # True whether or not the gem was already loaded: `require` answers false the second time,
  # which would stop a `driver(a) && driver(b)` before it loaded b.
  def driver(name)
    require name
    true
  rescue LoadError
    skip "the #{name} gem is not installed"
  end

  def url_of(variable)
    ENV.fetch(variable) { skip "#{variable} is not set" }
  end

  # Two clients on one store: the second is answered from it, with what the first was.
  def assert_shares_results(store)
    text = "hello #{SecureRandom.hex(8)}"
    first, sent_by_first = recording(RESULT, cache: store)
    second, sent_by_second = recording(RESULT, cache: store)
    heard = []
    [first, second].each { |client| client.instance_variable_set(:@on_cache_error, ->(error, _) { heard << error }) }

    assert_equal RESULT, first.analyze(text)
    assert_equal RESULT, second.analyze(text)
    assert_empty heard
    assert_equal [text], sent_by_first
    assert_empty sent_by_second
    DetoxifySh::Store.key(first.base_url, text)
  end

  def assert_keeps_in_redis(store, redis)
    key = assert_shares_results(store)

    assert_equal DetoxifySh::Store.encode(RESULT), redis.get(key)
    assert_includes 1..60, redis.ttl(key)
    assert_nil store.get("#{DetoxifySh::Store::KEY_PREFIX}#{SecureRandom.hex(32)}")
  ensure
    redis.del(key) if key
  end

  def test_redis_through_the_redis_gem
    url = url_of("DETOXIFY_TEST_REDIS_URL")
    driver("redis")
    redis = Redis.new(url: url, timeout: 1)
    assert_keeps_in_redis(DetoxifySh::RedisStore.new(redis, ttl_seconds: 60), redis)
  ensure
    redis&.close
  end

  def test_redis_through_redis_client
    url = url_of("DETOXIFY_TEST_REDIS_URL")
    driver("redis") && driver("redis-client")
    redis = Redis.new(url: url, timeout: 1)
    client = RedisClient.config(url: url, timeout: 1).new_client
    assert_keeps_in_redis(DetoxifySh::RedisStore.new(client, ttl_seconds: 60), redis)
    pooled = RedisClient.config(url: url, timeout: 1).new_pool(size: 2)
    assert_keeps_in_redis(DetoxifySh::RedisStore.new(pooled, ttl_seconds: 60), redis)
  ensure
    [redis, client, pooled].compact.each(&:close)
  end

  def test_redis_through_a_connection_pool
    url = url_of("DETOXIFY_TEST_REDIS_URL")
    driver("redis") && driver("connection_pool")
    redis = Redis.new(url: url, timeout: 1)
    pool = ConnectionPool.new(size: 2, timeout: 1) { Redis.new(url: url, timeout: 1) }
    assert_keeps_in_redis(DetoxifySh::RedisStore.new(pool, ttl_seconds: 60), redis)
  ensure
    pool&.shutdown(&:close)
    redis&.close
  end

  # A table of the test's own, a store on it with a clock the test moves, and the table dropped after.
  def with_table(dialect, database, run:)
    table = "detoxify_test_#{SecureRandom.hex(6)}"
    now = 1_000_000
    store = DetoxifySh::SqlStore.new(database, dialect: dialect, table: table, now: -> { now })
    store.create_table
    store.create_table
    yield store, ->(seconds) { now += seconds }, table
  ensure
    run.call("DROP TABLE IF EXISTS #{table}")
  end

  def assert_keeps_in_a_table(dialect, database, run:, count:)
    with_table(dialect, database, run: run) do |store, wait, table|
      key = assert_shares_results(store)
      assert_equal DetoxifySh::Store.encode(RESULT), store.get(key)
      assert_nil store.get("#{DetoxifySh::Store::KEY_PREFIX}#{SecureRandom.hex(32)}")

      # Kept again, the row is replaced and its time starts over.
      wait.call(DetoxifySh::Store::DEFAULT_TTL_SECONDS - 1)
      store.set(key, "again", 10)
      wait.call(9)
      assert_equal "again", store.get(key)
      wait.call(1)
      assert_nil store.get(key)

      # Past its time a row is not read, and purging removes it.
      assert_equal 1, count.call(table)
      store.purge_expired
      assert_equal 0, count.call(table)
    end
  end

  # A connection that does not write a notice when asked to create a table that is there.
  def quiet_postgres(url)
    PG.connect(url).tap { |connection| connection.exec("SET client_min_messages = warning") }
  end

  def test_postgresql_through_pg
    url = url_of("DETOXIFY_TEST_POSTGRES_URL")
    driver("pg")
    connection = quiet_postgres(url)
    assert_keeps_in_a_table(:postgres, connection, run: ->(sql) { connection.exec(sql) },
                                                   count: ->(table) { connection.exec("SELECT count(*) FROM #{table}").getvalue(0, 0).to_i })
  ensure
    connection&.close
  end

  def test_postgresql_through_a_pool_and_through_something_to_call
    url = url_of("DETOXIFY_TEST_POSTGRES_URL")
    driver("pg") && driver("connection_pool")
    connection = quiet_postgres(url)
    pool = ConnectionPool.new(size: 2, timeout: 1) { quiet_postgres(url) }
    run = ->(sql) { connection.exec(sql) }
    count = ->(table) { connection.exec("SELECT count(*) FROM #{table}").getvalue(0, 0).to_i }
    assert_keeps_in_a_table(:postgres, pool, run: run, count: count)
    assert_keeps_in_a_table(:postgres, pool.method(:with), run: run, count: count)
  ensure
    pool&.shutdown(&:close)
    connection&.close
  end

  def test_sqlite_through_sqlite3
    driver("sqlite3")
    [{}, { results_as_hash: true }].each do |options|
      database = SQLite3::Database.new(":memory:", **options)
      assert_keeps_in_a_table(:sqlite, database, run: ->(sql) { database.execute(sql) },
                                                 count: ->(table) { database.get_first_value("SELECT count(*) FROM #{table}") })
      database.close
    end
  end

  def test_mariadb_or_mysql_through_mysql2
    url = URI(url_of("DETOXIFY_TEST_MYSQL_URL"))
    driver("mysql2")
    client = Mysql2::Client.new(host: url.host, port: url.port || 3306, username: url.user, password: url.password,
                                database: url.path.delete_prefix("/"), read_timeout: 2)
    assert_keeps_in_a_table(:mysql, client, run: ->(sql) { client.query(sql) },
                                            count: ->(table) { client.query("SELECT count(*) AS n FROM #{table}").first["n"] })
  ensure
    client&.close
  end
end

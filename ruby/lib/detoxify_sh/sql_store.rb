# frozen_string_literal: true

module DetoxifySh
  # Keeps results in a table of your PostgreSQL, MariaDB, MySQL or SQLite database, through a
  # connection you already have:
  #
  #   cache = DetoxifySh::SqlStore.new(PG.connect(ENV["DATABASE_URL"]), dialect: :postgres)
  #   cache.create_table # once, or put cache.statements.create_table in a migration
  #   DetoxifySh::Client.new(cache: cache)
  #
  # It takes a `pg` connection (`exec_params`), a `sqlite3` database (`execute`) or a `mysql2`
  # client (`prepare`); a pool of them (anything with `with`, such as a ConnectionPool); or
  # something to `call` with a block that it gives a connection to, such as Sequel's
  # `DB.method(:synchronize)`. This gem does not depend on a database driver; it calls yours.
  class SqlStore
    DIALECTS = %i[postgres mysql sqlite].freeze
    DEFAULT_TABLE = "detoxify_cache"

    # The statements a store sends. Values are `?` in order, or `$1`… for PostgreSQL.
    Statements = Data.define(:create_table, :get, :set, :purge)

    UPSERTS = {
      postgres: "ON CONFLICT (cache_key) DO UPDATE SET cache_value = EXCLUDED.cache_value, " \
                "expires_at = EXCLUDED.expires_at",
      mysql: "ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value), expires_at = VALUES(expires_at)",
      sqlite: "ON CONFLICT (cache_key) DO UPDATE SET cache_value = excluded.cache_value, " \
              "expires_at = excluded.expires_at"
    }.freeze
    private_constant :UPSERTS

    # The statements for a dialect and a table, for a migration or a look at what a store does.
    def self.statements(dialect:, table: DEFAULT_TABLE)
      dialect = dialect.respond_to?(:to_sym) ? dialect.to_sym : dialect
      raise ArgumentError, "dialect must be :postgres, :mysql or :sqlite." unless DIALECTS.include?(dialect)
      # The name goes into the statement as written, so it may be nothing but a plain name.
      unless table.is_a?(String) && table.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
        raise ArgumentError, "table must be letters, digits and underscores, not starting with a digit."
      end

      Statements.new(
        create_table: "CREATE TABLE IF NOT EXISTS #{table} (cache_key VARCHAR(80) PRIMARY KEY, " \
                      "cache_value TEXT NOT NULL, expires_at BIGINT NOT NULL)",
        get: numbered(dialect, "SELECT cache_value FROM #{table} WHERE cache_key = ? AND expires_at > ?"),
        set: numbered(dialect, "INSERT INTO #{table} (cache_key, cache_value, expires_at) " \
                               "VALUES (?, ?, ?) #{UPSERTS.fetch(dialect)}"),
        purge: numbered(dialect, "DELETE FROM #{table} WHERE expires_at <= ?")
      )
    end

    def self.numbered(dialect, sql)
      index = 0
      (dialect == :postgres ? sql.gsub("?") { "$#{index += 1}" } : sql).freeze
    end
    private_class_method :numbered

    attr_reader :statements

    # dialect: :postgres, :mysql (MariaDB too) or :sqlite. table: its name, letters, digits
    # and underscores. ttl_seconds: how long a result is kept, in place of the client's six
    # hours. now: seconds since 1970 (for tests; the default is the clock).
    def initialize(database, dialect:, table: DEFAULT_TABLE, ttl_seconds: nil, now: -> { Time.now.to_i })
      @statements = self.class.statements(dialect: dialect, table: table)
      unless %i[with call exec_params execute prepare].any? { |name| database.respond_to?(name) }
        raise ArgumentError, "SqlStore needs a connection with exec_params, execute or prepare, or a pool of one."
      end

      @database = database
      @ttl_seconds = Store.checked_ttl(ttl_seconds)
      @now = now
      # One connection is used by one thread at a time; a pool hands each its own.
      @lock = Mutex.new
    end

    def get(key)
      row = run(@statements.get, [key, @now.call])
      value = row.is_a?(Hash) ? row["cache_value"] || row[:cache_value] : Array(row).first
      value.is_a?(String) ? value : nil
    end

    def set(key, value, ttl_seconds)
      run(@statements.set, [key, value, @now.call + (@ttl_seconds || ttl_seconds)])
      nil
    end

    # Deletes the rows past their time. They are never read; this only saves space.
    def purge_expired
      run(@statements.purge, [@now.call])
      nil
    end

    # Creates the table if it is not there. Never called for you.
    def create_table
      run(@statements.create_table, [])
      nil
    end

    private

    # Runs one statement and answers its first row, if it has one.
    def run(sql, values)
      checkout do |connection|
        if connection.respond_to?(:exec_params) then first_of(connection.exec_params(sql, values))
        elsif connection.respond_to?(:execute) then first_of(connection.execute(sql, values))
        else prepared(connection, sql, values)
        end
      end
    end

    # mysql2 binds values only in a prepared statement, which the server keeps until it is closed.
    def prepared(connection, sql, values)
      statement = connection.prepare(sql)
      first_of(statement.execute(*values))
    ensure
      statement.close if statement.respond_to?(:close)
    end

    def first_of(rows)
      rows.respond_to?(:first) ? rows.first : nil
    end

    def checkout(&)
      if @database.respond_to?(:with) then @database.with(&)
      elsif @database.respond_to?(:call) then @database.call(&)
      else @lock.synchronize { yield @database }
      end
    end
  end
end

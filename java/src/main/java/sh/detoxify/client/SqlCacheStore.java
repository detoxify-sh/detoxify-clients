package sh.detoxify.client;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.util.Objects;
import java.util.function.LongSupplier;
import java.util.regex.Pattern;
import javax.sql.DataSource;

/**
 * Keeps results in a table of your PostgreSQL, MariaDB, MySQL or SQLite database, through a
 * {@link DataSource} you already have. This library depends on no JDBC driver; it uses yours.
 *
 * <pre>{@code
 * SqlCacheStore cache = SqlCacheStore.of(dataSource, SqlDialect.POSTGRES);
 * cache.createTable(); // once, or put cache.createTableSql() in a migration
 * Detoxify detoxify = Detoxify.builder().cacheStore(cache).build();
 * }</pre>
 *
 * <p>It uses one table, {@value #DEFAULT_TABLE} unless {@link #withTable(String)} names
 * another, and never creates it unasked. Each read or write takes a connection from the
 * {@code DataSource} and gives it back, so a pooled one is best. Immutable.
 */
public final class SqlCacheStore implements CacheStore {
  /** The table's name unless {@link #withTable(String)} gives another. */
  public static final String DEFAULT_TABLE = "detoxify_cache";

  private static final Pattern PLAIN_NAME = Pattern.compile("[A-Za-z_][A-Za-z0-9_]*");

  private final DataSource dataSource;
  private final SqlDialect dialect;
  private final String table;
  /** Seconds, or 0 for the client's own. */
  private final long ttlSeconds;
  /** Seconds since 1970. */
  private final LongSupplier now;

  private SqlCacheStore(
      DataSource dataSource, SqlDialect dialect, String table, long ttlSeconds, LongSupplier now) {
    this.dataSource = Objects.requireNonNull(dataSource, "SqlCacheStore needs a DataSource.");
    this.dialect = Objects.requireNonNull(dialect, "SqlCacheStore needs a dialect.");
    // The name goes into the statements as written, so it may be nothing but a plain name.
    if (table == null || !PLAIN_NAME.matcher(table).matches()) {
      throw new IllegalArgumentException(
          "table must be letters, digits and underscores, not starting with a digit.");
    }
    this.table = table;
    this.ttlSeconds = ttlSeconds;
    this.now = now;
  }

  /** A store in the table {@value #DEFAULT_TABLE} of the database behind {@code dataSource}. */
  public static SqlCacheStore of(DataSource dataSource, SqlDialect dialect) {
    return new SqlCacheStore(
        dataSource, dialect, DEFAULT_TABLE, 0, () -> System.currentTimeMillis() / 1000);
  }

  /**
   * The same store in another table.
   *
   * @throws IllegalArgumentException unless the name is letters, digits and underscores, not
   *     starting with a digit
   */
  public SqlCacheStore withTable(String table) {
    return new SqlCacheStore(dataSource, dialect, table, ttlSeconds, now);
  }

  /**
   * The same store keeping each result this long, in place of the client's six hours.
   *
   * @throws IllegalArgumentException if {@code ttl} is less than a second
   */
  public SqlCacheStore withTtl(Duration ttl) {
    return new SqlCacheStore(dataSource, dialect, table, seconds(ttl), now);
  }

  /** The same store read against another clock, in seconds since 1970. For tests. */
  SqlCacheStore withClock(LongSupplier now) {
    return new SqlCacheStore(dataSource, dialect, table, ttlSeconds, now);
  }

  static long seconds(Duration ttl) {
    if (ttl == null || ttl.getSeconds() < 1) {
      throw new IllegalArgumentException("ttl must be a second or more.");
    }
    return ttl.getSeconds();
  }

  /** The statement that creates the table if it is not there, for a migration. */
  public String createTableSql() {
    return "CREATE TABLE IF NOT EXISTS "
        + table
        + " (cache_key VARCHAR(80) PRIMARY KEY, cache_value TEXT NOT NULL,"
        + " expires_at BIGINT NOT NULL)";
  }

  String getSql() {
    return "SELECT cache_value FROM " + table + " WHERE cache_key = ? AND expires_at > ?";
  }

  String setSql() {
    return "INSERT INTO "
        + table
        + " (cache_key, cache_value, expires_at) VALUES (?, ?, ?) "
        + dialect.upsert;
  }

  String purgeSql() {
    return "DELETE FROM " + table + " WHERE expires_at <= ?";
  }

  /** Creates the table if it is not there. Never called for you. */
  public void createTable() throws SQLException {
    update(createTableSql(), null, null, null);
  }

  /** Deletes the rows past their time. They are never read; this only saves space. */
  public void purgeExpired() throws SQLException {
    update(purgeSql(), null, null, now.getAsLong());
  }

  @Override
  public String get(String key) throws SQLException {
    try (Connection connection = dataSource.getConnection();
        PreparedStatement statement = connection.prepareStatement(getSql())) {
      statement.setString(1, key);
      statement.setLong(2, now.getAsLong());
      try (ResultSet rows = statement.executeQuery()) {
        return rows.next() ? rows.getString(1) : null;
      }
    }
  }

  @Override
  public void set(String key, String value, long ttlSeconds) throws SQLException {
    update(setSql(), key, value, now.getAsLong() + (this.ttlSeconds > 0 ? this.ttlSeconds : ttlSeconds));
  }

  /** Runs a statement that answers no rows, binding in order whichever values are not null. */
  private void update(String sql, String key, String value, Long time) throws SQLException {
    try (Connection connection = dataSource.getConnection();
        PreparedStatement statement = connection.prepareStatement(sql)) {
      int at = 0;

      if (key != null) statement.setString(++at, key);
      if (value != null) statement.setString(++at, value);
      if (time != null) statement.setLong(++at, time);
      statement.executeUpdate();
      // A pool may hand out connections that do not commit by themselves.
      if (!connection.getAutoCommit()) connection.commit();
    }
  }
}

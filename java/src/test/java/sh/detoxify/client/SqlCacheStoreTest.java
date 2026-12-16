package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assumptions.assumeTrue;

import java.io.IOException;
import java.lang.reflect.Proxy;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicLong;
import javax.sql.DataSource;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/**
 * The SQL store: its statements against conformance/cache.json, against a fake of JDBC, and
 * against real databases (SQLite always; PostgreSQL and MariaDB or MySQL when {@code
 * DETOXIFY_TEST_POSTGRES_URL} or {@code DETOXIFY_TEST_MYSQL_URL} names one).
 */
class SqlCacheStoreTest {
  /** JDBC as far as the store uses it, recording every statement, its values and each commit. */
  private static final class FakeJdbc {
    final List<String> log = new ArrayList<>();
    /** What a query answers: one row holding this, or no row when null. */
    String answer;
    boolean autoCommit = true;
    SQLException failure;

    private <T> T fake(Class<T> type, Handler handler) {
      return type.cast(
          Proxy.newProxyInstance(
              type.getClassLoader(),
              new Class<?>[] {type},
              (proxy, method, arguments) -> handler.handle(method.getName(), arguments)));
    }

    private interface Handler {
      Object handle(String method, Object[] arguments) throws Throwable;
    }

    DataSource dataSource() {
      return fake(DataSource.class, (method, arguments) -> connection());
    }

    private Connection connection() {
      return fake(
          Connection.class,
          (method, arguments) -> {
            switch (method) {
              case "prepareStatement":
                return statement((String) arguments[0]);
              case "getAutoCommit":
                return autoCommit;
              case "commit":
              case "close":
                log.add(method + " connection");
                return null;
              default:
                throw new UnsupportedOperationException(method);
            }
          });
    }

    private PreparedStatement statement(String sql) {
      List<Object> values = new ArrayList<>();

      return fake(
          PreparedStatement.class,
          (method, arguments) -> {
            switch (method) {
              case "setString":
              case "setLong":
                assertEquals(values.size() + 1, arguments[0]);
                values.add(arguments[1]);
                return null;
              case "executeQuery":
              case "executeUpdate":
                log.add(sql + " " + values);
                if (failure != null) throw failure;
                return method.equals("executeUpdate") ? (Object) 1 : rows();
              case "close":
                log.add("close statement");
                return null;
              default:
                throw new UnsupportedOperationException(method);
            }
          });
    }

    private ResultSet rows() {
      boolean[] read = {false};

      return fake(
          ResultSet.class,
          (method, arguments) -> {
            switch (method) {
              case "next":
                boolean first = !read[0];

                read[0] = true;
                return first && answer != null;
              case "getString":
                assertEquals(1, arguments[0]);
                return answer;
              case "close":
                return null;
              default:
                throw new UnsupportedOperationException(method);
            }
          });
    }
  }

  private static Map<?, ?> sql() throws IOException {
    return (Map<?, ?>) RecordingApi.spec().get("sql");
  }

  private static String named(Object statement, String table) {
    return ((String) statement).replace("{table}", table);
  }

  private static SqlDialect dialectOf(Object name) {
    return SqlDialect.valueOf(((String) name).toUpperCase(java.util.Locale.ROOT));
  }

  @Test
  void sendsTheStatementsEveryClientSends() throws IOException {
    Map<?, ?> sql = sql();
    List<?> dialects = (List<?>) sql.get("dialects");

    assertEquals(sql.get("table"), SqlCacheStore.DEFAULT_TABLE);
    assertEquals(SqlDialect.values().length, dialects.size());
    for (Object name : dialects) {
      for (String table : Arrays.asList((String) sql.get("table"), "My_cache2")) {
        SqlCacheStore store = SqlCacheStore.of(new FakeJdbc().dataSource(), dialectOf(name));

        if (!table.equals(sql.get("table"))) store = store.withTable(table);
        assertEquals(named(sql.get("createTable"), table), store.createTableSql());
        assertEquals(named(sql.get("get"), table), store.getSql());
        assertEquals(named(((Map<?, ?>) sql.get("set")).get(name), table), store.setSql());
        assertEquals(named(sql.get("purge"), table), store.purgeSql());
      }
    }
  }

  @Test
  void refusesATableNameThatIsNotAPlainName() {
    SqlCacheStore store = SqlCacheStore.of(new FakeJdbc().dataSource(), SqlDialect.POSTGRES);

    for (String table :
        Arrays.asList(
            "", "1cache", "my cache", "my-cache", "public.cache", "cache;drop", "\"cache\"",
            "cache`", "caché", "cache\n", null)) {
      assertThrows(IllegalArgumentException.class, () -> store.withTable(table), table);
    }
    for (String table : Arrays.asList("cache", "_c", "Cache_2")) store.withTable(table);
  }

  @Test
  void refusesToBeMadeOfNothingOrToKeepForLessThanASecond() {
    DataSource dataSource = new FakeJdbc().dataSource();

    assertThrows(NullPointerException.class, () -> SqlCacheStore.of(null, SqlDialect.SQLITE));
    assertThrows(NullPointerException.class, () -> SqlCacheStore.of(dataSource, null));
    for (Duration ttl : Arrays.asList(Duration.ZERO, Duration.ofMillis(999), Duration.ofSeconds(-1), null)) {
      assertThrows(
          IllegalArgumentException.class,
          () -> SqlCacheStore.of(dataSource, SqlDialect.SQLITE).withTtl(ttl));
    }
  }

  @Test
  void bindsItsValuesInOrderAndGivesTheConnectionBack() throws Exception {
    FakeJdbc jdbc = new FakeJdbc();
    SqlCacheStore store =
        SqlCacheStore.of(jdbc.dataSource(), SqlDialect.MYSQL).withClock(() -> 1_000);

    assertNull(store.get("k"));
    jdbc.answer = "v";
    assertEquals("v", store.get("k"));
    store.set("k", "v", 60);
    store.withTtl(Duration.ofSeconds(5)).set("k", "v", 60);
    store.purgeExpired();
    store.createTable();
    assertEquals(
        Arrays.asList(
            store.getSql() + " [k, 1000]",
            "close statement",
            "close connection",
            store.getSql() + " [k, 1000]",
            "close statement",
            "close connection",
            store.setSql() + " [k, v, 1060]",
            "close statement",
            "close connection",
            store.setSql() + " [k, v, 1005]",
            "close statement",
            "close connection",
            store.purgeSql() + " [1000]",
            "close statement",
            "close connection",
            store.createTableSql() + " []",
            "close statement",
            "close connection"),
        jdbc.log);
  }

  @Test
  void commitsOnAConnectionThatDoesNotCommitByItself() throws Exception {
    FakeJdbc jdbc = new FakeJdbc();
    SqlCacheStore store = SqlCacheStore.of(jdbc.dataSource(), SqlDialect.POSTGRES);

    jdbc.autoCommit = false;
    store.set("k", "v", 60);
    assertEquals("commit connection", jdbc.log.get(1));
  }

  @Test
  void aFailureIsTheDriversAndTheConnectionIsStillGivenBack() {
    FakeJdbc jdbc = new FakeJdbc();
    SqlCacheStore store = SqlCacheStore.of(jdbc.dataSource(), SqlDialect.POSTGRES);

    jdbc.failure = new SQLException("down");
    assertThrows(SQLException.class, () -> store.get("k"));
    assertThrows(SQLException.class, () -> store.set("k", "v", 60));
    assertEquals(2, Collections.frequency(jdbc.log, "close connection"));
  }

  @Test
  void keepsResultsInSqlite(@TempDir Path directory) throws Exception {
    Path file = Files.createTempFile(directory, "cache", ".db");

    inARealDatabase(new TestDataSource("jdbc:sqlite:" + file, null, null), SqlDialect.SQLITE);
  }

  @Test
  void keepsResultsInPostgres() throws Exception {
    String url = System.getenv("DETOXIFY_TEST_POSTGRES_URL");

    assumeTrue(url != null && !url.isEmpty(), "DETOXIFY_TEST_POSTGRES_URL is not set");
    inARealDatabase(TestDataSource.of(url, "postgresql"), SqlDialect.POSTGRES);
  }

  @Test
  void keepsResultsInMariaDbOrMySql() throws Exception {
    String url = System.getenv("DETOXIFY_TEST_MYSQL_URL");

    assumeTrue(url != null && !url.isEmpty(), "DETOXIFY_TEST_MYSQL_URL is not set");
    // MariaDB's driver also speaks to MySQL.
    inARealDatabase(TestDataSource.of(url, "mariadb"), SqlDialect.MYSQL);
  }

  /** Everything the store does, in a table of its own that is dropped afterwards. */
  private static void inARealDatabase(DataSource dataSource, SqlDialect dialect) throws Exception {
    String table = "detoxify_cache_java_" + UUID.randomUUID().toString().replace("-", "");
    AtomicLong now = new AtomicLong(System.currentTimeMillis() / 1000);
    SqlCacheStore store =
        SqlCacheStore.of(dataSource, dialect).withTable(table).withClock(now::get);
    List<Throwable> errors = Collections.synchronizedList(new ArrayList<>());
    String text = "a text for the SQL store " + UUID.randomUUID();

    store.createTable();
    store.createTable(); // Asked twice, it is still one table.
    try (RecordingApi api = new RecordingApi()) {
      Detoxify.Builder client =
          api.client()
              .cacheStore(store)
              .cacheTimeout(Duration.ofSeconds(5))
              .onCacheError((error, operation) -> errors.add(error));
      AnalyzeResult first = client.build().analyze(text);
      String key = StoreCache.key(api.url(), text);

      assertEquals(first, client.build().analyze(text));
      assertEquals(first, client.build().analyzeAsync(text).join());
      assertEquals(Arrays.asList(text), api.texts);
      assertEquals(Collections.emptyList(), errors);
      assertEquals(RecordingApi.OK, store.get(key));
      assertNull(store.get(StoreCache.key(api.url(), text + " never kept")));

      // Written again over itself: an upsert, not a second row or an error.
      store.set(key, "again", 60);
      assertEquals("again", store.get(key));
      assertEquals(1, count(dataSource, table));

      // A row is not read from the second its time is up, and purging is what deletes it.
      now.addAndGet(59);
      assertEquals("again", store.get(key));
      now.addAndGet(1);
      assertNull(store.get(key));
      assertEquals(1, count(dataSource, table));
      store.withTtl(Duration.ofSeconds(1_000)).set("kept", "longer", 60);
      store.purgeExpired();
      assertEquals(1, count(dataSource, table));
      now.addAndGet(999);
      assertEquals("longer", store.get("kept"));
    } finally {
      try (Connection connection = dataSource.getConnection();
          Statement statement = connection.createStatement()) {
        statement.executeUpdate("DROP TABLE " + table);
      }
    }
  }

  private static int count(DataSource dataSource, String table) throws SQLException {
    try (Connection connection = dataSource.getConnection();
        Statement statement = connection.createStatement();
        ResultSet rows = statement.executeQuery("SELECT COUNT(*) FROM " + table)) {
      assertTrue(rows.next());
      return rows.getInt(1);
    }
  }
}

package sh.detoxify.client;

import java.io.PrintWriter;
import java.net.URI;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;
import java.util.logging.Logger;
import javax.sql.DataSource;

/** The plainest DataSource: a new connection each time, from the driver on the class path. */
final class TestDataSource implements DataSource {
  private final String jdbcUrl;
  private final String user;
  private final String password;

  TestDataSource(String jdbcUrl, String user, String password) {
    this.jdbcUrl = jdbcUrl;
    this.user = user;
    this.password = password;
  }

  /**
   * From an address as the test variables give it ({@code postgres://user:password@host:port/db},
   * {@code mysql://…}), which JDBC spells differently.
   */
  static TestDataSource of(String url, String jdbcScheme) {
    URI address = URI.create(url);
    String[] login = address.getUserInfo() == null ? new String[0] : address.getUserInfo().split(":", 2);

    return new TestDataSource(
        "jdbc:"
            + jdbcScheme
            + "://"
            + address.getHost()
            + (address.getPort() < 0 ? "" : ":" + address.getPort())
            + address.getPath(),
        login.length > 0 ? login[0] : null,
        login.length > 1 ? login[1] : null);
  }

  @Override
  public Connection getConnection() throws SQLException {
    return user == null
        ? DriverManager.getConnection(jdbcUrl)
        : DriverManager.getConnection(jdbcUrl, user, password);
  }

  @Override
  public Connection getConnection(String username, String password) throws SQLException {
    return DriverManager.getConnection(jdbcUrl, username, password);
  }

  @Override
  public PrintWriter getLogWriter() {
    return null;
  }

  @Override
  public void setLogWriter(PrintWriter out) {}

  @Override
  public void setLoginTimeout(int seconds) {}

  @Override
  public int getLoginTimeout() {
    return 0;
  }

  @Override
  public Logger getParentLogger() throws SQLFeatureNotSupportedException {
    throw new SQLFeatureNotSupportedException();
  }

  @Override
  public <T> T unwrap(Class<T> type) throws SQLException {
    throw new SQLException("Not a wrapper.");
  }

  @Override
  public boolean isWrapperFor(Class<?> type) {
    return false;
  }
}

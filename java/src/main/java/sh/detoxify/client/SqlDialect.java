package sh.detoxify.client;

/** The database a {@link SqlCacheStore} talks to. */
public enum SqlDialect {
  POSTGRES(
      "ON CONFLICT (cache_key) DO UPDATE SET cache_value = EXCLUDED.cache_value,"
          + " expires_at = EXCLUDED.expires_at"),
  /** MySQL, and MariaDB too. */
  MYSQL(
      "ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value),"
          + " expires_at = VALUES(expires_at)"),
  SQLITE(
      "ON CONFLICT (cache_key) DO UPDATE SET cache_value = excluded.cache_value,"
          + " expires_at = excluded.expires_at");

  /** What this database writes after an INSERT to replace a row that is already there. */
  final String upsert;

  SqlDialect(String upsert) {
    this.upsert = upsert;
  }
}

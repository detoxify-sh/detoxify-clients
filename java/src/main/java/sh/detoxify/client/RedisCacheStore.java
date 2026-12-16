package sh.detoxify.client;

import java.time.Duration;
import java.util.Objects;

/**
 * Keeps results in Redis, or anything that speaks its protocol (Valkey, KeyDB, Dragonfly),
 * through a client you have already connected. This library depends on no Redis client, so
 * it is given yours as two functions, GET and SETEX:
 *
 * <pre>{@code
 * JedisPooled jedis = new JedisPooled("redis://localhost:6379");
 * Detoxify detoxify = Detoxify.builder()
 *     .cacheStore(RedisCacheStore.of(jedis::get, jedis::setex))
 *     .build();
 * }</pre>
 *
 * <p>The functions are called from several threads at once, so give them a client that allows
 * it (a pooled Jedis, Lettuce's commands). Immutable.
 */
public final class RedisCacheStore implements CacheStore {
  /** Redis's GET: the string under a key, or null. */
  @FunctionalInterface
  public interface Get {
    String get(String key) throws Exception;
  }

  /** Redis's SETEX: keeps a value under a key for some seconds. What it returns is ignored. */
  @FunctionalInterface
  public interface SetEx {
    void setex(String key, long seconds, String value) throws Exception;
  }

  private final Get get;
  private final SetEx setEx;
  /** Seconds, or 0 for the client's own. */
  private final long ttlSeconds;

  private RedisCacheStore(Get get, SetEx setEx, long ttlSeconds) {
    this.get = Objects.requireNonNull(get, "RedisCacheStore needs a function for GET.");
    this.setEx = Objects.requireNonNull(setEx, "RedisCacheStore needs a function for SETEX.");
    this.ttlSeconds = ttlSeconds;
  }

  /** A store that reads with {@code get} and writes with {@code setEx}. */
  public static RedisCacheStore of(Get get, SetEx setEx) {
    return new RedisCacheStore(get, setEx, 0);
  }

  /**
   * The same store keeping each result this long, in place of the client's six hours.
   *
   * @throws IllegalArgumentException if {@code ttl} is less than a second
   */
  public RedisCacheStore withTtl(Duration ttl) {
    return new RedisCacheStore(get, setEx, SqlCacheStore.seconds(ttl));
  }

  @Override
  public String get(String key) throws Exception {
    return get.get(key);
  }

  @Override
  public void set(String key, String value, long ttlSeconds) throws Exception {
    setEx.setex(key, this.ttlSeconds > 0 ? this.ttlSeconds : ttlSeconds, value);
  }
}

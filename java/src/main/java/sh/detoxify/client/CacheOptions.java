package sh.detoxify.client;

import java.time.Duration;
import java.util.function.LongSupplier;

/**
 * How a {@link Detoxify} client keeps the results of recent calls.
 *
 * <p>Up to {@code maxSize} results are kept, the least recently used going first; 0 keeps none.
 * Each is kept {@code maxAge} after it was fetched, however often it is read; a null {@code
 * maxAge} keeps it until it is pushed out. Immutable.
 */
public final class CacheOptions {
  /** How many results a client keeps by default. */
  public static final int DEFAULT_MAX_SIZE = 1000;

  /** How long a client keeps a result by default. */
  public static final Duration DEFAULT_MAX_AGE = Duration.ofHours(6);

  private static final CacheOptions DEFAULTS =
      new CacheOptions(DEFAULT_MAX_SIZE, DEFAULT_MAX_AGE, System::nanoTime);
  private static final CacheOptions DISABLED = new CacheOptions(0, null, System::nanoTime);

  private final int maxSize;
  private final Duration maxAge;
  private final LongSupplier nanoTime;

  private CacheOptions(int maxSize, Duration maxAge, LongSupplier nanoTime) {
    if (maxSize < 0) throw new IllegalArgumentException("The cache's maxSize must be 0 or more.");
    if (maxAge != null && (maxAge.isZero() || maxAge.isNegative())) {
      throw new IllegalArgumentException("The cache's maxAge must be more than 0, or null.");
    }
    this.maxSize = maxSize;
    this.maxAge = maxAge;
    this.nanoTime = nanoTime;
  }

  /** 1000 results, each kept six hours. */
  public static CacheOptions defaults() {
    return DEFAULTS;
  }

  /** Keeps no results. */
  public static CacheOptions disabled() {
    return DISABLED;
  }

  /**
   * Keeps up to {@code maxSize} results, each for {@code maxAge} (null: until pushed out).
   *
   * @throws IllegalArgumentException if {@code maxSize} is negative or {@code maxAge} is not
   *     positive
   */
  public static CacheOptions of(int maxSize, Duration maxAge) {
    return new CacheOptions(maxSize, maxAge, System::nanoTime);
  }

  /** The same settings read against another clock, in nanoseconds. For tests. */
  CacheOptions withClock(LongSupplier nanoTime) {
    return new CacheOptions(maxSize, maxAge, nanoTime);
  }

  public int getMaxSize() {
    return maxSize;
  }

  /** How long a result is kept, or null for no limit. */
  public Duration getMaxAge() {
    return maxAge;
  }

  LongSupplier getClock() {
    return nanoTime;
  }

  @Override
  public String toString() {
    return "CacheOptions{maxSize=" + maxSize + ", maxAge=" + maxAge + "}";
  }
}

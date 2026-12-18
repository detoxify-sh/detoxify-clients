package sh.detoxify.client;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.Duration;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.SynchronousQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.BiConsumer;

/**
 * A client's results in a {@link CacheStore}: the key and value every Detoxify client uses, and
 * the rule that a store never fails a call.
 *
 * <p>A store blocks, so each read or write takes a thread of this class's own pool: never the
 * caller's, which may be one that must not block. A call not answered within the time limit is
 * given up on (and its thread interrupted, for a store that heeds it), so a store that hangs
 * costs each call the limit and no more.
 */
final class StoreCache {
  static final String KEY_PREFIX = "detoxify:v1:";

  /** The prefix of a key for a request that names a model. */
  static final String MODEL_KEY_PREFIX = "detoxify:v3:";

  /** How long a result is kept: as long as in memory, from when it was fetched. */
  static final long TTL_SECONDS = CacheOptions.DEFAULT_MAX_AGE.getSeconds();

  static final Duration DEFAULT_TIMEOUT = Duration.ofMillis(250);

  /**
   * The most store calls under way at once, counting those given up on that have yet to
   * return. A call beyond it is a failed one. Without a limit, a store that hangs for good
   * would take a thread for every call until there were no more.
   */
  static final int MAX_THREADS = 64;

  private static final AtomicInteger THREADS = new AtomicInteger();

  /** Threads are made as needed, are daemons, and go away after a minute without work. */
  private static final ExecutorService POOL =
      new ThreadPoolExecutor(
          0,
          MAX_THREADS,
          60,
          TimeUnit.SECONDS,
          new SynchronousQueue<>(),
          work -> {
            Thread thread = new Thread(work, "detoxify-cache-" + THREADS.incrementAndGet());

            thread.setDaemon(true);
            return thread;
          });

  private final CacheStore store;
  private final Duration timeout;
  /** Null when nobody is to be told of failures. */
  private final BiConsumer<Throwable, CacheOperation> onError;

  StoreCache(CacheStore store, Duration timeout, BiConsumer<Throwable, CacheOperation> onError) {
    this.store = store;
    this.timeout = timeout;
    this.onError = onError;
  }

  /**
   * The key a result is kept under: a hash of the address and the text, never the text itself,
   * so a store holds nothing a person wrote. {@code baseUrl} has no slash at its end. For a
   * request that names no model.
   */
  static String key(String baseUrl, String text) {
    return key(baseUrl, text, null);
  }

  /**
   * The key of a request for {@code model}, or for none when it is null. With no model named
   * the key is what it was before there were models to name, so results kept then are still
   * found; a named model has a prefix and a hash of its own.
   */
  static String key(String baseUrl, String text, String model) {
    MessageDigest sha256;

    try {
      sha256 = MessageDigest.getInstance("SHA-256");
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException(e); // Every Java runtime and Android has SHA-256.
    }
    StringBuilder key = new StringBuilder(model == null ? KEY_PREFIX : MODEL_KEY_PREFIX);
    String hashed = model == null ? baseUrl + "\n" + text : baseUrl + "\n" + model + "\n" + text;

    for (byte b : sha256.digest(hashed.getBytes(StandardCharsets.UTF_8))) {
      key.append(Character.forDigit((b >> 4) & 0xf, 16)).append(Character.forDigit(b & 0xf, 16));
    }
    return key.toString();
  }

  /** A result as a store keeps it: the API's own JSON, and nothing else. */
  static String encode(AnalyzeResult result) {
    Scores scores = result.getScores();
    Double[] others = scores.others();
    StringBuilder json =
        new StringBuilder("{\"model\":")
            .append(Json.quote(result.getModel()))
            .append(",\"scores\":{\"toxicity\":")
            .append(scores.getToxicity());

    // The scores the result has, in the API's order.
    for (int i = 0; i < others.length; i++) {
      if (others[i] != null) {
        json.append(",\"").append(Detoxify.SCORE_FIELDS[i + 1]).append("\":").append(others[i]);
      }
    }
    return json.append("}}").toString();
  }

  /** What a store answered, as a result; null for anything that is not one. */
  static AnalyzeResult decode(String value) {
    if (value == null) return null;
    try {
      return Detoxify.readResult(Json.parse(value));
    } catch (RuntimeException e) {
      return null;
    }
  }

  /** The result kept under {@code key}, or null. Never fails. */
  CompletableFuture<AnalyzeResult> get(String key) {
    return call(CacheOperation.GET, () -> decode(store.get(key)));
  }

  /** Keeps a result under {@code key}. Never fails; done when it is kept or given up on. */
  CompletableFuture<Void> set(String key, AnalyzeResult result) {
    String value = encode(result);

    return call(
        CacheOperation.SET,
        () -> {
          store.set(key, value, TTL_SECONDS);
          return null;
        });
  }

  /**
   * One read or write of the store, which may throw or never return. Neither fails the future:
   * it completes with null, and the failure goes to the hook first.
   */
  private <T> CompletableFuture<T> call(CacheOperation operation, Callable<T> work) {
    CompletableFuture<T> done = new CompletableFuture<>();
    // Whichever of the answer and the time limit comes first settles the call; the other does
    // nothing.
    AtomicBoolean settled = new AtomicBoolean();
    Future<?> running;

    try {
      running =
          POOL.submit(
              () -> {
                T value = null;
                Throwable failure = null;

                try {
                  value = work.call();
                } catch (Throwable thrown) {
                  failure = thrown;
                }
                if (!settled.compareAndSet(false, true)) return;
                if (failure != null) report(failure, operation);
                done.complete(value);
              });
    } catch (RejectedExecutionException busy) {
      report(
          new IllegalStateException(
              "The cache store has " + MAX_THREADS + " calls under way and can take no more.",
              busy),
          operation);
      done.complete(null);
      return done;
    }
    Future<?> limit =
        Detoxify.Timer.INSTANCE.schedule(
            () -> {
              if (!settled.compareAndSet(false, true)) return;
              running.cancel(true);
              // Not on the timer's one thread: the hook is the caller's code, and so is
              // whatever waits on the call.
              CompletableFuture.runAsync(
                  () -> {
                    report(
                        new TimeoutException(
                            "The cache store did not answer within " + timeout.toMillis() + " ms."),
                        operation);
                    done.complete(null);
                  });
            },
            timeout.toNanos(),
            TimeUnit.NANOSECONDS);

    done.whenComplete((value, failure) -> limit.cancel(false));
    return done;
  }

  /** Tells the hook, which must not be able to fail a call either. */
  private void report(Throwable failure, CacheOperation operation) {
    if (onError == null) return;
    try {
      onError.accept(failure, operation);
    } catch (Throwable ignored) {
      // A hook that throws is its author's to fix; the call goes on.
    }
  }
}

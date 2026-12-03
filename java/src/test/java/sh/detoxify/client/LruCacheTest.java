package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.atomic.AtomicLong;
import org.junit.jupiter.api.Test;

class LruCacheTest {
  private final AtomicLong now = new AtomicLong();

  private LruCache<String, Integer> cache(int maxSize, Duration maxAge) {
    return new LruCache<>(CacheOptions.of(maxSize, maxAge).withClock(now::get));
  }

  private void at(Duration elapsed) {
    now.set(elapsed.toNanos());
  }

  @Test
  void returnsWhatWasStoredAndNothingForAKeyItDoesNotHold() {
    LruCache<String, Integer> cache = new LruCache<>(CacheOptions.defaults());
    cache.put("a", 1);
    assertEquals(1, cache.get("a"));
    assertNull(cache.get("b"));
  }

  @Test
  void defaultsTo1000EntriesKeptSixHours() {
    assertEquals(1000, CacheOptions.defaults().getMaxSize());
    assertEquals(Duration.ofHours(6), CacheOptions.defaults().getMaxAge());
    assertEquals(0, CacheOptions.disabled().getMaxSize());
  }

  @Test
  void evictsTheLeastRecentlyUsedWhereReadingAnEntryUsesIt() {
    LruCache<String, Integer> cache = cache(2, null);
    cache.put("a", 1);
    cache.put("b", 2);
    cache.get("a");
    cache.put("c", 3);
    assertNull(cache.get("b"));
    assertEquals(1, cache.get("a"));
    assertEquals(3, cache.get("c"));
    assertEquals(2, cache.size());
  }

  @Test
  void expiresAnEntryMaxAgeAfterItWasStoredHoweverOftenItIsRead() {
    LruCache<String, Integer> cache = cache(10, Duration.ofSeconds(100));
    cache.put("a", 1);
    at(Duration.ofSeconds(60));
    assertEquals(1, cache.get("a"));
    at(Duration.ofSeconds(99));
    assertEquals(1, cache.get("a"));
    at(Duration.ofSeconds(100));
    assertNull(cache.get("a"));
    assertEquals(0, cache.size());
  }

  @Test
  void measuresAgeAcrossTheClocksWrap() {
    now.set(Long.MAX_VALUE - 10);
    LruCache<String, Integer> cache = cache(10, Duration.ofNanos(100));
    cache.put("a", 1);
    now.set(Long.MIN_VALUE + 50);
    assertEquals(1, cache.get("a"));
    now.set(Long.MIN_VALUE + 89);
    assertNull(cache.get("a"));
  }

  @Test
  void keepsEntriesIndefinitelyWithNoMaxAge() {
    LruCache<String, Integer> cache = cache(10, null);
    cache.put("a", 1);
    at(Duration.ofDays(365));
    assertEquals(1, cache.get("a"));
  }

  @Test
  void replacesAnEntryStoredAgainAndRestartsItsAge() {
    LruCache<String, Integer> cache = cache(2, Duration.ofSeconds(100));
    cache.put("a", 1);
    cache.put("b", 2);
    at(Duration.ofSeconds(90));
    cache.put("a", 10);
    assertEquals(2, cache.size());
    at(Duration.ofSeconds(180));
    assertEquals(10, cache.get("a"));
    assertNull(cache.get("b"));
  }

  @Test
  void keepsNothingWithMaxSize0() {
    LruCache<String, Integer> cache = cache(0, null);
    cache.put("a", 1);
    assertNull(cache.get("a"));
  }

  @Test
  void clears() {
    LruCache<String, Integer> cache = cache(10, null);
    cache.put("a", 1);
    cache.clear();
    assertNull(cache.get("a"));
  }

  @Test
  void refusesASizeOrAnAgeThatMakesNoSense() {
    assertThrows(IllegalArgumentException.class, () -> CacheOptions.of(-1, null));
    assertThrows(IllegalArgumentException.class, () -> CacheOptions.of(1, Duration.ZERO));
    assertThrows(IllegalArgumentException.class, () -> CacheOptions.of(1, Duration.ofSeconds(-5)));
  }

  @Test
  void isSafeToShareBetweenThreads() throws InterruptedException {
    LruCache<Integer, Integer> cache = new LruCache<>(CacheOptions.of(50, null));
    List<Thread> threads = new ArrayList<>();
    for (int n = 0; n < 8; n++) {
      int offset = n;
      threads.add(
          new Thread(
              () -> {
                for (int i = 0; i < 2000; i++) {
                  cache.put((offset + i) % 200, i);
                  cache.get((offset * 7 + i) % 200);
                }
              }));
    }
    for (Thread thread : threads) thread.start();
    for (Thread thread : threads) thread.join();
    assertEquals(50, cache.size());
  }
}

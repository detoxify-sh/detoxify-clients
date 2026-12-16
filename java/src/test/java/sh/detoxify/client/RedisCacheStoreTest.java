package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assumptions.assumeTrue;

import java.io.IOException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import redis.clients.jedis.JedisPooled;

/**
 * The Redis store, against a fake of a Redis client and, when {@code DETOXIFY_TEST_REDIS_URL}
 * names one, a real Redis through Jedis.
 */
class RedisCacheStoreTest {
  /** A Redis client as Jedis and Lettuce shape theirs: get, and setex answering "OK". */
  private static final class FakeRedis {
    final Map<String, String> entries = new HashMap<>();
    final List<String> commands = new ArrayList<>();

    String get(String key) {
      commands.add("GET " + key);
      return entries.get(key);
    }

    String setex(String key, long seconds, String value) {
      commands.add("SETEX " + key + " " + seconds + " " + value);
      entries.put(key, value);
      return "OK";
    }
  }

  @Test
  void readsWithGetAndWritesWithSetex() throws Exception {
    FakeRedis redis = new FakeRedis();
    RedisCacheStore store = RedisCacheStore.of(redis::get, redis::setex);

    assertNull(store.get("k"));
    store.set("k", "v", 21_600);
    assertEquals("v", store.get("k"));
    assertEquals(Arrays.asList("GET k", "SETEX k 21600 v", "GET k"), redis.commands);
  }

  @Test
  void keepsResultsForItsOwnLifetimeWhenGivenOne() throws Exception {
    FakeRedis redis = new FakeRedis();
    RedisCacheStore store = RedisCacheStore.of(redis::get, redis::setex);

    store.withTtl(Duration.ofMinutes(1)).set("k", "v", 21_600);
    store.set("k", "v", 21_600);
    assertEquals(Arrays.asList("SETEX k 60 v", "SETEX k 21600 v"), redis.commands);
    for (Duration ttl : Arrays.asList(Duration.ZERO, Duration.ofMillis(999), null)) {
      assertThrows(IllegalArgumentException.class, () -> store.withTtl(ttl));
    }
  }

  @Test
  void refusesToBeMadeOfNothing() {
    FakeRedis redis = new FakeRedis();

    assertThrows(NullPointerException.class, () -> RedisCacheStore.of(null, redis::setex));
    assertThrows(NullPointerException.class, () -> RedisCacheStore.of(redis::get, null));
  }

  @Test
  void whatTheClientThrowsIsWhatTheStoreThrows() {
    RedisCacheStore store =
        RedisCacheStore.of(
            key -> {
              throw new IOException("down");
            },
            (key, seconds, value) -> {
              throw new IOException("down");
            });

    assertThrows(IOException.class, () -> store.get("k"));
    assertThrows(IOException.class, () -> store.set("k", "v", 1));
  }

  @Test
  void aClientKeepsItsResultsThroughIt() throws Exception {
    FakeRedis redis = new FakeRedis();

    try (RecordingApi api = new RecordingApi()) {
      Detoxify.Builder client =
          api.client().cacheStore(RedisCacheStore.of(redis::get, redis::setex));
      AnalyzeResult first = client.build().analyze("hi");
      String key = StoreCache.key(api.url(), "hi");

      assertEquals(first, client.build().analyze("hi"));
      assertEquals(Arrays.asList("hi"), api.texts);
      assertEquals(
          Arrays.asList("GET " + key, "SETEX " + key + " 21600 " + RecordingApi.OK, "GET " + key),
          redis.commands);
    }
  }

  @Test
  void keepsResultsInARealRedis() throws Exception {
    String url = System.getenv("DETOXIFY_TEST_REDIS_URL");

    assumeTrue(url != null && !url.isEmpty(), "DETOXIFY_TEST_REDIS_URL is not set");
    List<Throwable> errors = Collections.synchronizedList(new ArrayList<>());
    String text = "a text for the Redis store " + UUID.randomUUID();
    List<String> keys = new ArrayList<>();

    try (JedisPooled jedis = new JedisPooled(url);
        RecordingApi api = new RecordingApi()) {
      RedisCacheStore store = RedisCacheStore.of(jedis::get, jedis::setex);
      Detoxify.Builder client =
          api.client()
              .cacheStore(store)
              .cacheTimeout(Duration.ofSeconds(5))
              .onCacheError((error, operation) -> errors.add(error));
      String key = StoreCache.key(api.url(), text);
      String short_ = StoreCache.key(api.url(), text + " kept a minute");

      keys.add(key);
      keys.add(short_);
      try {
        AnalyzeResult first = client.build().analyze(text);

        assertEquals(first, client.build().analyze(text));
        assertEquals(first, client.build().analyzeAsync(text).join());
        assertEquals(Arrays.asList(text), api.texts);
        assertEquals(Collections.emptyList(), errors);
        assertEquals(RecordingApi.OK, jedis.get(key));
        assertNull(store.get(StoreCache.key(api.url(), text + " never kept")));

        long ttl = jedis.ttl(key);

        assertTrue(ttl > StoreCache.TTL_SECONDS - 60 && ttl <= StoreCache.TTL_SECONDS, "ttl " + ttl);
        store.withTtl(Duration.ofMinutes(1)).set(short_, "v", StoreCache.TTL_SECONDS);
        ttl = jedis.ttl(short_);
        assertTrue(ttl > 0 && ttl <= 60, "ttl " + ttl);
        // Written again over itself.
        store.set(key, "again", 60);
        assertEquals("again", store.get(key));
      } finally {
        jedis.del(keys.toArray(new String[0]));
      }
    }
  }
}

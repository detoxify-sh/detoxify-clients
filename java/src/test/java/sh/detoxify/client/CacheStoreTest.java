package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeoutException;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** A client keeping its results in a store, against conformance/cache.json and a fake store. */
class CacheStoreTest {
  /** A store in memory that records what it was asked. */
  private static final class MapStore implements CacheStore {
    final Map<String, String> entries = new ConcurrentHashMap<>();
    final List<Long> ttls = Collections.synchronizedList(new ArrayList<>());

    @Override
    public String get(String key) {
      return entries.get(key);
    }

    @Override
    public void set(String key, String value, long ttlSeconds) {
      entries.put(key, value);
      ttls.add(ttlSeconds);
    }
  }

  private RecordingApi api;

  @BeforeEach
  void start() throws IOException {
    api = new RecordingApi();
  }

  @AfterEach
  void stop() {
    api.close();
  }

  private static AnalyzeResult resultOf(Map<?, ?> json) {
    Map<?, ?> scores = (Map<?, ?>) json.get("scores");

    return new AnalyzeResult(
        (String) json.get("model"),
        // A score the result does not list is null, as the client reads it.
        Scores.of(
            (Double) scores.get("toxicity"),
            (Double) scores.get("severe_toxicity"),
            (Double) scores.get("obscene"),
            (Double) scores.get("threat"),
            (Double) scores.get("insult"),
            (Double) scores.get("identity_attack"),
            (Double) scores.get("sexual_explicit")));
  }

  @Test
  void carriesTheSharedConstants() throws IOException {
    Map<?, ?> spec = RecordingApi.spec();

    assertEquals(spec.get("keyPrefix"), StoreCache.KEY_PREFIX);
    assertEquals(((Double) spec.get("ttlSeconds")).longValue(), StoreCache.TTL_SECONDS);
    assertEquals(
        ((Double) spec.get("timeoutMs")).longValue(), StoreCache.DEFAULT_TIMEOUT.toMillis());
  }

  @Test
  void makesTheKeysEveryClientMakes() throws IOException {
    List<?> keys = (List<?>) RecordingApi.spec().get("keys");

    assertFalse(keys.isEmpty());
    for (Object entry : keys) {
      Map<?, ?> example = (Map<?, ?>) entry;

      // An example without a model is a request that names none.
      assertEquals(
          example.get("key"),
          StoreCache.key(
              (String) example.get("baseUrl"),
              (String) example.get("text"),
              (String) example.get("model")));
    }
  }

  @Test
  void keepsEachModelsResultsUnderAKeyOfItsOwnAndNoModelsUnderTheDefaults() {
    MapStore store = new MapStore();
    Detoxify detoxify = api.client().cacheStore(store).build();
    AnalyzeResult oneScore =
        new AnalyzeResult("textdetox", Scores.of(0.9, null, null, null, null, null));

    assertEquals("original", detoxify.analyze("hello").getModel());
    assertEquals(oneScore, detoxify.analyze("hello", AnalyzeOptions.model("textdetox")));
    // Each again: answered by the store, one entry each.
    detoxify.analyze("hello");
    assertEquals(oneScore, detoxify.analyzeAsync("hello", AnalyzeOptions.model("textdetox")).join());
    // And by a client whose own model it is.
    assertEquals(oneScore, api.client().cacheStore(store).model("textdetox").build().analyze("hello"));
    // The default model named is no model named: answered by the store, never sent.
    assertEquals("original", detoxify.analyze("hello", AnalyzeOptions.model("original")).getModel());
    assertEquals(
        "original", api.client().cacheStore(store).model("original").build().analyze("hello").getModel());

    assertEquals(Arrays.asList("hello", "hello"), api.texts);
    assertEquals(Arrays.asList(null, "textdetox"), api.models);
    Map<String, String> expected = new HashMap<>();

    expected.put(StoreCache.key(api.url(), "hello"), RecordingApi.OK);
    expected.put(StoreCache.key(api.url(), "hello", "textdetox"), RecordingApi.ONE_SCORE);
    assertEquals(expected, store.entries);
    assertEquals(StoreCache.key(api.url(), "hello"), StoreCache.key(api.url(), "hello", "original"));
  }

  @Test
  void usesTheAddressWithoutTheSlashesAtItsEnd() {
    MapStore store = new MapStore();

    api.client().baseUrl(api.url() + "//").cacheStore(store).build().analyze("hello");
    assertEquals(
        Collections.singleton(StoreCache.key(api.url(), "hello")), store.entries.keySet());
  }

  @Test
  void readsTheValuesEveryClientReads() throws IOException {
    List<?> values = (List<?>) RecordingApi.spec().get("values");

    assertFalse(values.isEmpty());
    for (Object entry : values) {
      Map<?, ?> example = (Map<?, ?>) entry;
      AnalyzeResult expected = resultOf((Map<?, ?>) example.get("result"));

      assertEquals(expected, StoreCache.decode((String) example.get("value")));
      // And what this client writes, it and any other client reads as the same result.
      assertEquals(expected, StoreCache.decode(StoreCache.encode(expected)));
    }
  }

  @Test
  void writesTheApisJsonCompactly() throws IOException {
    Map<?, ?> first = (Map<?, ?>) ((List<?>) RecordingApi.spec().get("values")).get(0);

    assertEquals(
        first.get("value"), StoreCache.encode(resultOf((Map<?, ?>) first.get("result"))));
  }

  @Test
  void writesOnlyTheScoresAResultHasInTheApisOrder() {
    assertEquals(
        RecordingApi.ONE_SCORE,
        StoreCache.encode(
            new AnalyzeResult("textdetox", Scores.of(0.9, null, null, null, null, null))));
    assertEquals(
        "{\"model\":\"a-later-model\",\"scores\":{\"toxicity\":0.9,\"threat\":0.2,\"insult\":0.7}}",
        StoreCache.encode(
            new AnalyzeResult("a-later-model", Scores.of(0.9, null, null, 0.2, 0.7, null))));
  }

  @Test
  void readsAnInvalidValueAsAMiss() throws IOException {
    List<?> invalid = (List<?>) RecordingApi.spec().get("invalidValues");

    assertFalse(invalid.isEmpty());
    for (Object value : invalid) assertNull(StoreCache.decode((String) value), (String) value);
    assertNull(StoreCache.decode(null));
  }

  @Test
  void readsTheDefaultModelsAnswerWithOnlyToxicityAsAResult() {
    assertEquals(
        new AnalyzeResult("original", Scores.of(0.4, null, null, null, null, null)),
        StoreCache.decode("{\"model\":\"original\",\"scores\":{\"toxicity\":0.4}}"));
  }

  @Test
  void sharesAHitBetweenTwoClients() {
    MapStore store = new MapStore();
    AnalyzeResult first = api.client().cacheStore(store).build().analyze("hi");
    Detoxify second = api.client().cacheStore(store).build();

    assertEquals(first, second.analyze("hi"));
    assertEquals(first, second.analyzeAsync("hi").join());
    assertEquals(Arrays.asList("hi"), api.texts);
    assertEquals(Arrays.asList(StoreCache.TTL_SECONDS), store.ttls);
  }

  @Test
  void keepsResultsInTheStoreAndNotInMemory() {
    MapStore store = new MapStore();
    Detoxify detoxify = api.client().cacheStore(store).build();

    detoxify.analyze("hi");
    store.entries.clear();
    detoxify.analyze("hi");
    assertEquals(Arrays.asList("hi", "hi"), api.texts);
  }

  @Test
  void neverHoldsTheText() {
    MapStore store = new MapStore();
    String text = "a text nobody else should read";

    api.client().cacheStore(store).build().analyze(text);
    assertEquals(1, store.entries.size());
    store.entries.forEach(
        (key, value) -> {
          assertTrue(key.matches("detoxify:v4:[0-9a-f]{64}"), key);
          assertFalse(value.contains(text));
          assertEquals(RecordingApi.OK, value);
        });
  }

  @Test
  void doesNotKeepAnError() {
    MapStore store = new MapStore();
    Detoxify detoxify = api.client().cacheStore(store).build();

    api.statuses = Arrays.asList(400, 200);
    assertThrows(InvalidRequestException.class, () -> detoxify.analyze("hi"));
    assertTrue(store.entries.isEmpty());
    detoxify.analyze("hi");
    detoxify.analyze("hi");
    assertEquals(Arrays.asList("hi", "hi"), api.texts);
  }

  @Test
  void replacesAValueThatIsNotAResult() {
    MapStore store = new MapStore();
    String key = StoreCache.key(api.url(), "hi");
    List<String> reported = new ArrayList<>();

    store.entries.put(key, "{\"model\":\"original\"}");
    api.client()
        .cacheStore(store)
        .onCacheError((error, operation) -> reported.add(operation.toString()))
        .build()
        .analyze("hi");
    assertEquals(Arrays.asList("hi"), api.texts);
    assertEquals(RecordingApi.OK, store.entries.get(key));
    // Rubbish is a miss, not a failure of the store.
    assertEquals(Collections.emptyList(), reported);
  }

  @Test
  void aStoreThatThrowsNeverFailsACall() {
    List<String> reported = Collections.synchronizedList(new ArrayList<>());
    CacheStore broken =
        new CacheStore() {
          @Override
          public String get(String key) throws Exception {
            throw new IOException("down");
          }

          @Override
          public void set(String key, String value, long ttlSeconds) {
            throw new IllegalStateException("down");
          }
        };
    Detoxify detoxify =
        api.client()
            .cacheStore(broken)
            .onCacheError((error, operation) -> reported.add(operation + ": " + error.getMessage()))
            .build();

    assertEquals("original", detoxify.analyze("hi").getModel());
    assertEquals("original", detoxify.analyzeAsync("hi").join().getModel());
    assertEquals(Arrays.asList("hi", "hi"), api.texts);
    assertEquals(Arrays.asList("GET: down", "SET: down", "GET: down", "SET: down"), reported);
  }

  @Test
  void aStoreThatHangsIsGivenUpOnAfterTheTimeLimit() throws Exception {
    CountDownLatch release = new CountDownLatch(1);
    CountDownLatch interrupted = new CountDownLatch(2);
    List<String> reported = Collections.synchronizedList(new ArrayList<>());
    CacheStore hung =
        new CacheStore() {
          private String hang() {
            try {
              release.await();
            } catch (InterruptedException e) {
              interrupted.countDown();
            }
            return null;
          }

          @Override
          public String get(String key) {
            return hang();
          }

          @Override
          public void set(String key, String value, long ttlSeconds) {
            hang();
          }
        };
    Detoxify detoxify =
        api.client()
            .cacheStore(hung)
            .cacheTimeout(Duration.ofMillis(40))
            .onCacheError(
                (error, operation) -> {
                  assertTrue(error instanceof TimeoutException, String.valueOf(error));
                  reported.add(operation.toString());
                })
            .build();
    long started = System.nanoTime();

    try {
      assertEquals("original", detoxify.analyze("hi").getModel());
      assertTrue(Duration.ofNanos(System.nanoTime() - started).toMillis() < 2_000);
      assertEquals(Arrays.asList("hi"), api.texts);
      assertEquals(Arrays.asList("GET", "SET"), reported);
      // The abandoned calls are interrupted, for a store that heeds it.
      assertTrue(interrupted.await(2, java.util.concurrent.TimeUnit.SECONDS));
    } finally {
      release.countDown();
    }
  }

  @Test
  void aStoreThatNeverReturnsTakesOnlySoManyThreads() throws Exception {
    CountDownLatch release = new CountDownLatch(1);
    List<String> reported = Collections.synchronizedList(new ArrayList<>());
    // As a driver stuck on a dead connection is: it does not heed an interrupt.
    CacheStore stuck =
        new CacheStore() {
          private String hang() {
            while (true) {
              try {
                release.await();
                return null;
              } catch (InterruptedException e) {
                // Stays stuck.
              }
            }
          }

          @Override
          public String get(String key) {
            return hang();
          }

          @Override
          public void set(String key, String value, long ttlSeconds) {
            hang();
          }
        };
    Detoxify detoxify =
        api.client()
            .cacheStore(stuck)
            .cacheTimeout(Duration.ofMillis(40))
            .onCacheError((error, operation) -> reported.add(error.getClass().getSimpleName()))
            .build();

    try {
      for (int call = 0; call < StoreCache.MAX_THREADS; call++) {
        assertEquals("original", detoxify.analyze("text " + call).getModel());
      }
      assertEquals(StoreCache.MAX_THREADS, api.texts.size());
      assertEquals(StoreCache.MAX_THREADS, Collections.frequency(reported, "TimeoutException"));
      // The rest found every thread taken, and were refused at once.
      assertEquals(
          StoreCache.MAX_THREADS, Collections.frequency(reported, "IllegalStateException"));
    } finally {
      release.countDown();
    }
  }

  @Test
  void aHookThatThrowsNeverFailsACall() {
    CacheStore broken =
        new CacheStore() {
          @Override
          public String get(String key) {
            throw new IllegalStateException("down");
          }

          @Override
          public void set(String key, String value, long ttlSeconds) {
            throw new IllegalStateException("down");
          }
        };
    Detoxify detoxify =
        api.client()
            .cacheStore(broken)
            .onCacheError(
                (error, operation) -> {
                  throw new IllegalStateException("the hook broke");
                })
            .build();

    assertEquals("original", detoxify.analyze("hi").getModel());
    assertEquals("original", detoxify.analyzeAsync("hi").join().getModel());
  }

  @Test
  void aStoreThatAnswersTheWrongThingIsAMiss() {
    CacheStore rubbish =
        new CacheStore() {
          @Override
          public String get(String key) {
            return "not json";
          }

          @Override
          public void set(String key, String value, long ttlSeconds) {}
        };

    assertEquals("original", api.client().cacheStore(rubbish).build().analyze("hi").getModel());
  }

  @Test
  void refusesATimeLimitThatIsNotMoreThan0() {
    for (Duration limit : Arrays.asList(Duration.ZERO, Duration.ofMillis(-1), null)) {
      assertThrows(IllegalArgumentException.class, () -> Detoxify.builder().cacheTimeout(limit));
    }
  }

  @Test
  void theLastOfCacheAndCacheStoreWins() {
    MapStore store = new MapStore();
    Detoxify memory = api.client().cacheStore(store).cache(CacheOptions.defaults()).build();

    memory.analyze("hi");
    memory.analyze("hi");
    assertTrue(store.entries.isEmpty());
    assertEquals(Arrays.asList("hi"), api.texts);

    Detoxify stored = api.client().cache(CacheOptions.disabled()).cacheStore(store).build();

    stored.analyze("hi");
    stored.analyze("hi");
    assertEquals(1, store.entries.size());
    assertEquals(Arrays.asList("hi", "hi"), api.texts);
  }

  @Test
  void keepsEachSegmentOfALongTextUnderItsOwnKey() {
    MapStore store = new MapStore();
    String sentence = "This sentence is here to fill a request. ";
    StringBuilder text = new StringBuilder();

    while (text.length() <= Detoxify.MAX_TEXT_LENGTH) text.append(sentence);
    Detoxify detoxify = api.client().cacheStore(store).build();

    assertEquals(2, detoxify.analyzeSegments(text.toString()).size());
    assertEquals(2, store.entries.size());
    assertNotNull(store.entries.get(StoreCache.key(api.url(), api.texts.get(1))));
    detoxify.analyze(text.toString());
    assertEquals(2, api.texts.size());
  }

  @Test
  void aClientInClientModeKeepsResultsButNeverItsKey() {
    MapStore store = new MapStore();
    Detoxify detoxify =
        Detoxify.builder()
            .publishableKey("dtxp_secret-of-the-app")
            .maxRetries(0)
            .baseUrl(api.url())
            .cacheStore(store)
            .build();

    assertEquals(Mode.CLIENT, detoxify.getMode());
    detoxify.analyze("hi");
    detoxify.analyze("hi");
    assertEquals(Arrays.asList("hi"), api.texts);
    store.entries.forEach(
        (key, value) -> assertFalse((key + value).contains("dtxp_"), key + value));
  }
}

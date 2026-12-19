package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/**
 * Asynchronous calls (submit, getResult, waitForResult), against a server that records what it
 * is sent. What every client must do is in the conformance cases; these are this client's own.
 */
class AsyncCallsTest {
  private static final String OK =
      "{\"model\":\"original\",\"scores\":{\"toxicity\":0.1,\"severe_toxicity\":0.1,"
          + "\"obscene\":0.1,\"threat\":0.1,\"insult\":0.1,\"identity_attack\":0.1}}";
  private static final String TAKEN =
      "{\"id\":\"abc\",\"status\":\"pending\",\"environment\":\"production\"}";
  private static final String PENDING = "{\"id\":\"abc\",\"status\":\"pending\"}";
  private static final String COMPLETED =
      "{\"id\":\"abc\",\"status\":\"completed\",\"result\":" + OK + "}";

  private HttpServer server;
  /** Each request: its method, its path and its body, as they were sent. */
  private final List<String> requests = Collections.synchronizedList(new ArrayList<>());
  /** Each request's Content-Type header, or null where it had none. */
  private final List<String> contentTypes = Collections.synchronizedList(new ArrayList<>());
  /** What a request for a result is answered with, in turn; the last repeats. */
  private volatile List<String> results = Arrays.asList(PENDING);
  private int asked;

  @BeforeEach
  void start() throws IOException {
    server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
    server.createContext(
        "/v1/analyze",
        exchange -> {
          String body = record(exchange);
          boolean submitted = ((Map<?, ?>) Json.parse(body)).containsKey("environment");

          answer(exchange, submitted ? 202 : 200, submitted ? TAKEN : OK);
        });
    server.createContext(
        "/v1/results/",
        exchange -> {
          record(exchange);
          String result;

          synchronized (requests) {
            result = results.get(Math.min(asked++, results.size() - 1));
          }
          answer(exchange, 200, result);
        });
    server.start();
  }

  private String record(HttpExchange exchange) throws IOException {
    String body = new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);

    contentTypes.add(exchange.getRequestHeaders().getFirst("content-type"));
    requests.add(
        exchange.getRequestMethod() + " " + exchange.getRequestURI().getRawPath() + " " + body);
    return body;
  }

  private static void answer(HttpExchange exchange, int status, String body) throws IOException {
    byte[] answer = body.getBytes(StandardCharsets.UTF_8);

    exchange.sendResponseHeaders(status, answer.length);
    try (OutputStream out = exchange.getResponseBody()) {
      out.write(answer);
    }
  }

  @AfterEach
  void stop() {
    server.stop(0);
  }

  /** A client of this server, through each transport in turn. */
  private List<Detoxify.Builder> clients() {
    List<Detoxify.Builder> clients = new ArrayList<>();

    for (Transport transport : new Transport[] {null, new UrlConnectionTransport()}) {
      Detoxify.Builder builder =
          Detoxify.builder()
              .apiKey("dtx_test")
              .maxRetries(0)
              .baseUrl("http://127.0.0.1:" + server.getAddress().getPort());

      clients.add(transport == null ? builder : builder.transport(transport));
    }
    return clients;
  }

  private Detoxify.Builder client() {
    return clients().get(0);
  }

  @Test
  void submitIsNotAnsweredFromAWarmCacheAndDoesNotFillIt() {
    Detoxify detoxify = client().build();

    detoxify.analyze("hi");
    assertEquals(new Submission("abc", "pending", "production"), detoxify.submit("hi", "production"));
    assertEquals(1, detoxify.submitLarge("hi", "production").size());
    detoxify.submitAsync("new", "production", AnalyzeOptions.model("unbiased")).join();
    detoxify.analyze("new", AnalyzeOptions.model("unbiased"));
    // Answered from memory, as it was before any of that.
    detoxify.analyze("hi");
    assertEquals(
        Arrays.asList(
            "POST /v1/analyze {\"text\":\"hi\"}",
            "POST /v1/analyze {\"text\":\"hi\",\"environment\":\"production\"}",
            "POST /v1/analyze {\"text\":\"hi\",\"environment\":\"production\"}",
            "POST /v1/analyze {\"text\":\"new\",\"model\":\"unbiased\",\"environment\":\"production\"}",
            "POST /v1/analyze {\"text\":\"new\",\"model\":\"unbiased\"}"),
        requests);
  }

  @Test
  void submitAndGetResultLeaveACacheStoreAlone() {
    Map<String, String> entries = new ConcurrentHashMap<>();
    List<String> calls = Collections.synchronizedList(new ArrayList<>());
    CacheStore store =
        new CacheStore() {
          @Override
          public String get(String key) {
            calls.add("get");
            return entries.get(key);
          }

          @Override
          public void set(String key, String value, long ttlSeconds) {
            calls.add("set");
            entries.put(key, value);
          }
        };
    Detoxify detoxify = client().cacheStore(store).build();

    results = Arrays.asList(COMPLETED);
    detoxify.submit("hi", "production");
    detoxify.submitLarge("hi", "production");
    detoxify.getResult("abc");
    detoxify.waitForResult("abc");
    assertEquals(Collections.emptyList(), calls);
    assertEquals(4, requests.size());
  }

  @Test
  void getResultSendsAGetWithNoBody() {
    results = Arrays.asList(COMPLETED);
    for (Detoxify.Builder builder : clients()) {
      AsyncResult result = builder.build().getResult("abc");

      assertEquals(AsyncResult.Status.COMPLETED, result.getStatus());
      assertEquals("completed", result.getStatus().toString());
      assertEquals("abc", result.getId());
      assertEquals(0.1, result.getResult().getScores().getToxicity());
      assertNull(result.getError());
    }
    assertEquals(Arrays.asList("GET /v1/results/abc ", "GET /v1/results/abc "), requests);
    assertEquals(Arrays.asList(null, null), contentTypes);
  }

  @Test
  void theIdIsOneSegmentOfThePathWhateverItHolds() {
    assertEquals(
        "a%2Fb%20c%3F%C3%A9%2A%2B%21%27%28%29%25-._~%F0%9F%98%80",
        Detoxify.pathSegment("a/b c?é*+!'()%-._~😀"));
    for (Detoxify.Builder builder : clients()) builder.build().getResult("../v1/analyze?x=1 2");
    assertEquals(
        Arrays.asList(
            "GET /v1/results/..%2Fv1%2Fanalyze%3Fx%3D1%202 ",
            "GET /v1/results/..%2Fv1%2Fanalyze%3Fx%3D1%202 "),
        requests);
  }

  @Test
  void refusesAMissingEnvironmentOrIdBeforeSendingAnything() {
    Detoxify detoxify = client().build();

    assertThrows(NullPointerException.class, () -> detoxify.submit(null, "production"));
    assertThrows(NullPointerException.class, () -> detoxify.submit("hi", null));
    assertThrows(IllegalArgumentException.class, () -> detoxify.submit("hi", ""));
    assertThrows(NullPointerException.class, () -> detoxify.submitAsync("hi", null));
    assertThrows(IllegalArgumentException.class, () -> detoxify.submitLarge("hi", ""));
    assertThrows(NullPointerException.class, () -> detoxify.submitLargeAsync("hi", null));
    assertThrows(NullPointerException.class, () -> detoxify.getResult(null));
    assertThrows(IllegalArgumentException.class, () -> detoxify.getResult(""));
    assertThrows(IllegalArgumentException.class, () -> detoxify.getResultAsync(""));
    assertThrows(NullPointerException.class, () -> detoxify.waitForResult(null));
    assertThrows(IllegalArgumentException.class, () -> detoxify.waitForResult("", Duration.ofSeconds(1)));
    assertThrows(IllegalArgumentException.class, () -> detoxify.waitForResultAsync(""));
    // A model with no name is a mistake in the setup, as it is for analyze.
    DetoxifyException error =
        assertThrows(
            DetoxifyException.class,
            () -> detoxify.submit("hi", "production", AnalyzeOptions.model("")));

    assertEquals("invalid_configuration", error.getCode());
    assertTrue(
        detoxify
            .submitLargeAsync("hi", "production", AnalyzeOptions.model(""))
            .isCompletedExceptionally());
    assertEquals(Collections.emptyList(), requests);
  }

  @Test
  void aClientInClientModeIsToldSoWhateverElseIsWrong() {
    Detoxify detoxify =
        Detoxify.builder().publishableKey("dtxp_app").baseUrl(client().build().getBaseUrl()).build();

    for (CompletableFuture<?> refused :
        Arrays.asList(
            detoxify.submitAsync(null, null),
            detoxify.submitLargeAsync("hi", ""),
            detoxify.getResultAsync(null),
            detoxify.waitForResultAsync(""))) {
      CompletionException thrown = assertThrows(CompletionException.class, refused::join);

      assertEquals("invalid_configuration", ((DetoxifyException) thrown.getCause()).getCode());
    }
    assertEquals(
        "invalid_configuration",
        assertThrows(DetoxifyException.class, () -> detoxify.waitForResult("abc")).getCode());
    assertEquals(Collections.emptyList(), requests);
  }

  @Test
  void waitsHalfASecondThenTwiceAsLongUpToFiveAndForAMinuteUnlessTold() {
    List<Double> delays = Collections.synchronizedList(new ArrayList<>());
    Detoxify detoxify =
        client()
            .waiter(
                delay -> {
                  delays.add(delay.toMillis() / 1000.0);
                  return CompletableFuture.completedFuture(null);
                })
            .build();
    DetoxifyException error =
        assertThrows(DetoxifyException.class, () -> detoxify.waitForResult("abc"));

    assertEquals(DetoxifyException.class, error.getClass());
    assertEquals("wait_timeout", error.getCode());
    assertNull(error.getStatus());
    // The message says how long was waited.
    assertEquals("The result was still pending after 57.5 seconds of waiting.", error.getMessage());
    assertEquals(
        Arrays.asList(0.5, 1.0, 2.0, 4.0, 5.0, 5.0, 5.0, 5.0, 5.0, 5.0, 5.0, 5.0, 5.0, 5.0),
        delays);
    assertEquals(15, requests.size());

    delays.clear();
    assertEquals(
        "The result was still pending after 1.5 seconds of waiting.",
        assertThrows(
                DetoxifyException.class, () -> detoxify.waitForResult("abc", Duration.ofSeconds(2)))
            .getMessage());
    assertEquals(Arrays.asList(0.5, 1.0), delays);

    // No time to wait is one ask.
    delays.clear();
    CompletionException thrown =
        assertThrows(
            CompletionException.class,
            () -> detoxify.waitForResultAsync("abc", Duration.ZERO).join());

    assertEquals(
        "The result was still pending after 0 seconds of waiting.", thrown.getCause().getMessage());
    assertEquals(Collections.emptyList(), delays);
    assertEquals(15 + 3 + 1, requests.size());
  }

  @Test
  void returnsTheResultOnceItIsNoLongerPending() {
    List<Duration> delays = Collections.synchronizedList(new ArrayList<>());

    results = Arrays.asList(PENDING, PENDING, COMPLETED);
    AsyncResult result =
        client()
            .waiter(
                delay -> {
                  delays.add(delay);
                  return CompletableFuture.completedFuture(null);
                })
            .build()
            .waitForResult("abc", null);

    assertEquals(AsyncResult.Status.COMPLETED, result.getStatus());
    assertEquals(Arrays.asList(Duration.ofMillis(500), Duration.ofSeconds(1)), delays);
  }

  @Test
  void cancellingTheWaitStopsTheAsking() throws Exception {
    CompletableFuture<Void> waiting = new CompletableFuture<>();
    CountDownLatch reached = new CountDownLatch(1);
    CompletableFuture<AsyncResult> result =
        client()
            .waiter(
                delay -> {
                  reached.countDown();
                  return waiting;
                })
            .build()
            .waitForResultAsync("abc");

    assertTrue(reached.await(10, TimeUnit.SECONDS));
    assertEquals(1, requests.size());
    assertTrue(result.cancel(false));
    // The wait under way ends, and nothing more is asked.
    waiting.complete(null);
    Thread.sleep(100);
    assertEquals(1, requests.size());
    assertTrue(result.isCancelled());
  }
}

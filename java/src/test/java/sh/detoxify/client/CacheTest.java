package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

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
import java.util.concurrent.atomic.AtomicLong;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** The client's cache, against a server that records the texts it is sent. */
class CacheTest {
  private static final String OK =
      "{\"model\":\"original\",\"scores\":{\"toxicity\":0.1,\"severe_toxicity\":0.1,"
          + "\"obscene\":0.1,\"threat\":0.1,\"insult\":0.1,\"identity_attack\":0.1}}";
  private static final String ONE_SCORE = "{\"model\":\"textdetox\",\"scores\":{\"toxicity\":0.9}}";
  private static final String INVALID =
      "{\"error\":{\"code\":\"invalid_request\",\"message\":\"No.\"}}";

  private HttpServer server;
  private final List<String> texts = Collections.synchronizedList(new ArrayList<>());
  /** Each request's body, as it was sent. */
  private final List<String> bodies = Collections.synchronizedList(new ArrayList<>());
  /** The statuses to answer with in turn; the last repeats. */
  private volatile List<Integer> statuses = Arrays.asList(200);

  @BeforeEach
  void start() throws IOException {
    server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
    server.createContext(
        "/v1/analyze",
        exchange -> {
          String body = new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
          Map<?, ?> sent = (Map<?, ?>) Json.parse(body);
          bodies.add(body);
          texts.add((String) sent.get("text"));
          int status = statuses.get(Math.min(texts.size(), statuses.size()) - 1);
          String ok = "textdetox".equals(sent.get("model")) ? ONE_SCORE : OK;
          byte[] answer = (status == 200 ? ok : INVALID).getBytes(StandardCharsets.UTF_8);
          exchange.sendResponseHeaders(status, answer.length);
          try (OutputStream out = exchange.getResponseBody()) {
            out.write(answer);
          }
        });
    server.start();
  }

  @AfterEach
  void stop() {
    server.stop(0);
  }

  private Detoxify.Builder client() {
    return Detoxify.builder()
        .apiKey(null)
        .baseUrl("http://127.0.0.1:" + server.getAddress().getPort());
  }

  @Test
  void answersTheSameTextAgainFromMemoryByDefault() {
    Detoxify detoxify = client().build();
    AnalyzeResult first = detoxify.analyze("hi");
    assertSame(first, detoxify.analyze("hi"));
    assertSame(first, detoxify.analyzeAsync("hi").join());
    assertEquals(Arrays.asList("hi"), texts);
  }

  @Test
  void callsTheApiForADifferentText() {
    Detoxify detoxify = client().build();
    for (String text : Arrays.asList("hi", "hi ", "Hi")) detoxify.analyze(text);
    assertEquals(Arrays.asList("hi", "hi ", "Hi"), texts);
  }

  @Test
  void keepsEachModelsAnswerForATextApartAndNoModelsWithTheDefaults() {
    Detoxify detoxify = client().build();

    for (int round = 0; round < 2; round++) {
      assertEquals("original", detoxify.analyze("hi").getModel());
      assertEquals(
          new AnalyzeResult("textdetox", Scores.of(0.9, null, null, null, null, null)),
          detoxify.analyze("hi", AnalyzeOptions.model("textdetox")));
      // The default model named is no model named: answered from memory both times.
      assertEquals(0.1, detoxify.analyze("hi", AnalyzeOptions.model("original")).getScores().getInsult());
    }
    // A text that looks like a model and a text is still only a text.
    detoxify.analyze("9:textdetoxhi");
    detoxify.analyzeAsync("8:originalhi").join();

    assertEquals(
        Arrays.asList(
            "{\"text\":\"hi\"}",
            "{\"text\":\"hi\",\"model\":\"textdetox\"}",
            "{\"text\":\"9:textdetoxhi\"}",
            "{\"text\":\"8:originalhi\"}"),
        bodies);
  }

  @Test
  void takesAModelForEveryCallWhichACallMayReplaceAndRefusesOneWithNoName() {
    Detoxify detoxify = client().cache(CacheOptions.disabled()).model("textdetox").build();

    assertEquals("textdetox", detoxify.getModel());
    assertNull(client().build().getModel());
    assertNull(detoxify.analyze("hi").getScores().getInsult());
    detoxify.analyze("hi", AnalyzeOptions.model("another"));
    // No model of the call's own is the client's.
    detoxify.analyze("hi", AnalyzeOptions.defaults());
    detoxify.analyzeSegments("hi", AnalyzeOptions.model(null));
    detoxify.analyze("hi", null);
    assertEquals(
        Arrays.asList(
            "{\"text\":\"hi\",\"model\":\"textdetox\"}",
            "{\"text\":\"hi\",\"model\":\"another\"}",
            "{\"text\":\"hi\",\"model\":\"textdetox\"}",
            "{\"text\":\"hi\",\"model\":\"textdetox\"}",
            "{\"text\":\"hi\",\"model\":\"textdetox\"}"),
        bodies);

    DetoxifyException atBuild =
        assertThrows(DetoxifyException.class, () -> client().model("").build());
    DetoxifyException atCall =
        assertThrows(
            DetoxifyException.class, () -> detoxify.analyze("hi", AnalyzeOptions.model("")));

    assertEquals("invalid_configuration", atBuild.getCode());
    assertEquals("invalid_configuration", atCall.getCode());
    assertTrue(detoxify.analyzeAsync("hi", AnalyzeOptions.model("")).isCompletedExceptionally());
    assertEquals(5, bodies.size());
  }

  @Test
  void doesNotKeepAnError() {
    statuses = Arrays.asList(400, 200);
    Detoxify detoxify = client().build();
    assertThrows(InvalidRequestException.class, () -> detoxify.analyze("hi"));
    detoxify.analyzeAsync("hi").join();
    detoxify.analyze("hi");
    assertEquals(Arrays.asList("hi", "hi"), texts);
  }

  @Test
  void isOffWhenDisabledNullOrSize0() {
    for (CacheOptions cache : Arrays.asList(CacheOptions.disabled(), null, CacheOptions.of(0, null))) {
      texts.clear();
      Detoxify detoxify = client().cache(cache).build();
      detoxify.analyze("hi");
      detoxify.analyzeAsync("hi").join();
      assertEquals(Arrays.asList("hi", "hi"), texts, String.valueOf(cache));
    }
  }

  @Test
  void followsTheSizeAndAgeItIsGiven() {
    AtomicLong now = new AtomicLong();
    Detoxify detoxify =
        client().cache(CacheOptions.of(1, Duration.ofSeconds(1)).withClock(now::get)).build();
    detoxify.analyze("a");
    detoxify.analyze("b");
    detoxify.analyze("a");
    now.set(Duration.ofMillis(999).toNanos());
    detoxify.analyze("a");
    now.set(Duration.ofSeconds(1).toNanos());
    detoxify.analyze("a");
    assertEquals(Arrays.asList("a", "b", "a", "a"), texts);
  }
}

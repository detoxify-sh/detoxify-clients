package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.net.ServerSocket;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.regex.Pattern;
import java.util.stream.Stream;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.DynamicTest;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestFactory;

/**
 * Plays every case in conformance/cases.json against this client, blocking and async.
 * The rules for a runner are at the top of that file.
 */
class ConformanceTest {
  private static final Path CONFORMANCE = Paths.get("..", "conformance").toAbsolutePath().normalize();
  private static final HttpClient HTTP = HttpClient.newHttpClient();
  private static Process server;
  private static String serverUrl;
  private static Map<?, ?> cases;

  @BeforeAll
  static void start() throws Exception {
    cases =
        (Map<?, ?>)
            Json.parse(
                new String(Files.readAllBytes(CONFORMANCE.resolve("cases.json")), StandardCharsets.UTF_8));
    String given = System.getenv("DETOXIFY_CONFORMANCE_URL");

    if (given != null && !given.isEmpty()) {
      serverUrl = given;
      return;
    }
    server =
        new ProcessBuilder("node", CONFORMANCE.resolve("server.mjs").toString())
            .redirectError(ProcessBuilder.Redirect.INHERIT)
            .start();
    serverUrl =
        new BufferedReader(new InputStreamReader(server.getInputStream(), StandardCharsets.UTF_8))
            .readLine()
            .trim();
  }

  @AfterAll
  static void stop() {
    if (server != null) server.destroy();
  }

  @Test
  void carriesTheApisLongestText() {
    assertEquals(((Double) cases.get("maxTextLength")).intValue(), Detoxify.MAX_TEXT_LENGTH);
  }

  @TestFactory
  Stream<DynamicTest> blocking() {
    return tests(false);
  }

  @TestFactory
  Stream<DynamicTest> async() {
    return tests(true);
  }

  private Stream<DynamicTest> tests(boolean async) {
    return ((List<?>) cases.get("cases"))
        .stream().map(entry -> (Map<?, ?>) entry)
            .map(entry -> DynamicTest.dynamicTest((String) entry.get("name"), () -> play(entry, async)));
  }

  private static int closedPort() throws Exception {
    try (ServerSocket socket = new ServerSocket(0)) {
      return socket.getLocalPort();
    }
  }

  /** A case's text: its text, then each of its repeat runs. */
  private static String textOf(Map<?, ?> entry) {
    StringBuilder text = new StringBuilder((String) entry.get("text"));

    if (entry.get("repeat") != null) {
      for (Object each : (List<?>) entry.get("repeat")) {
        Map<?, ?> run = (Map<?, ?>) each;
        String unit = (String) run.get("unit");
        for (int times = ((Double) run.get("times")).intValue(); times > 0; times--) text.append(unit);
      }
    }
    return text.toString();
  }

  private static AnalyzeResult resultOf(Object expected) {
    Map<?, ?> scores = (Map<?, ?>) ((Map<?, ?>) expected).get("scores");

    return new AnalyzeResult(
        (String) ((Map<?, ?>) expected).get("model"),
        new Scores(
            (Double) scores.get("toxicity"),
            (Double) scores.get("severe_toxicity"),
            (Double) scores.get("obscene"),
            (Double) scores.get("threat"),
            (Double) scores.get("insult"),
            (Double) scores.get("identity_attack")));
  }

  private static HttpResponse<String> control(String method, String path) throws Exception {
    return HTTP.send(
        HttpRequest.newBuilder(URI.create(serverUrl + path))
            .method(method, HttpRequest.BodyPublishers.noBody())
            .build(),
        HttpResponse.BodyHandlers.ofString());
  }

  private static void play(Map<?, ?> entry, boolean async) throws Exception {
    String name = (String) entry.get("name");
    Map<?, ?> client = (Map<?, ?>) entry.get("client");
    Map<?, ?> expect = (Map<?, ?>) entry.get("expect");
    Map<?, ?> env = entry.get("env") == null ? Collections.emptyMap() : (Map<?, ?>) entry.get("env");
    String apiKey = (String) cases.get("apiKey");
    List<Double> delays = Collections.synchronizedList(new ArrayList<>());

    control("DELETE", "/_requests/" + name);
    Detoxify.Builder builder =
        Detoxify.builder()
            .baseUrl(
                "refused".equals(entry.get("connect"))
                    ? "http://127.0.0.1:" + closedPort()
                    : serverUrl + "/case/" + name)
            .environment(variable -> (String) env.get(variable))
            .waiter(
                delay -> {
                  delays.add(delay.toNanos() / 1e9);
                  return CompletableFuture.completedFuture(null);
                });
    if (client.containsKey("apiKey")) builder.apiKey((String) client.get("apiKey"));
    if (client.containsKey("maxRetries")) builder.maxRetries(((Double) client.get("maxRetries")).intValue());
    if (client.containsKey("timeoutMs")) {
      builder.timeout(Duration.ofMillis(((Double) client.get("timeoutMs")).longValue()));
    }
    if (client.containsKey("splitLongTexts")) {
      builder.splitLongTexts((Boolean) client.get("splitLongTexts"));
    }
    Detoxify detoxify = builder.build();
    String text = textOf(entry);
    // What the call returned: a result from analyze, a list of them from analyzeSegments.
    Object result = null;
    DetoxifyException error = null;

    try {
      if ("analyzeSegments".equals(entry.get("method"))) {
        result = async ? detoxify.analyzeSegmentsAsync(text).join() : detoxify.analyzeSegments(text);
      } else {
        result = async ? detoxify.analyzeAsync(text).join() : detoxify.analyze(text);
      }
    } catch (CompletionException e) {
      error = (DetoxifyException) e.getCause();
    } catch (DetoxifyException e) {
      error = e;
    }

    if (expect.containsKey("results")) {
      if (error != null) fail("expected results, got " + error);
      List<AnalyzeResult> wanted = new ArrayList<>();
      for (Object each : (List<?>) expect.get("results")) wanted.add(resultOf(each));
      assertEquals(wanted, result);
    } else if (expect.containsKey("result")) {
      if (error != null) fail("expected a result, got " + error);
      assertEquals(resultOf(expect.get("result")), result);
    } else {
      Map<?, ?> want = (Map<?, ?>) expect.get("error");
      assertNotNull(error, "expected an error");
      String javaClass = ((String) want.get("class")).replaceAll("Error$", "Exception");
      assertEquals(javaClass, error.getClass().getSimpleName());
      Map<String, Object> actual = new LinkedHashMap<>();
      actual.put("code", error.getCode());
      actual.put("status", error.getStatus() == null ? null : error.getStatus().doubleValue());
      actual.put("helpUrl", error.getHelpUrl());
      actual.put("details", details(error.getDetails()));
      actual.put("retryAfter", error.getRetryAfter() == null ? null : error.getRetryAfter().doubleValue());
      Map<String, Object> expected = new LinkedHashMap<>();
      for (String key : actual.keySet()) expected.put(key, want.get(key));
      assertEquals(expected, actual);
      if (want.containsKey("message")) assertEquals(want.get("message"), error.getMessage());
      assertFalse(error.toString().contains(apiKey));
      assertFalse(String.valueOf(error.getMessage()).contains(apiKey));
    }

    List<?> planned = expect.get("delays") == null ? Collections.emptyList() : (List<?>) expect.get("delays");
    assertEquals(planned.size(), delays.size(), "delays " + delays);
    for (int retry = 0; retry < planned.size(); retry++) {
      double actual = delays.get(retry);
      if ("backoff".equals(planned.get(retry))) {
        assertTrue(actual >= 0.25 * Math.pow(2, retry) && actual <= 0.75 * Math.pow(2, retry), "backoff " + actual);
      } else {
        assertEquals((Double) planned.get(retry), actual, 1e-9);
      }
    }

    List<?> requests = (List<?>) Json.parse(control("GET", "/_requests/" + name).body());
    if (expect.get("attempts") != null) {
      assertEquals(((Double) expect.get("attempts")).intValue(), requests.size());
    }
    Pattern userAgent = Pattern.compile((String) cases.get("userAgent"));
    List<?> segments = (List<?>) expect.get("segments");
    StringBuilder sent = new StringBuilder();
    for (int index = 0; index < requests.size(); index++) {
      Map<?, ?> request = (Map<?, ?>) requests.get(index);
      Map<?, ?> headers = (Map<?, ?>) request.get("headers");
      assertEquals("POST", request.get("method"));
      assertEquals("/v1/analyze", request.get("path"));
      assertTrue(((String) headers.get("content-type")).startsWith("application/json"));
      assertTrue(userAgent.matcher((String) headers.get("user-agent")).find(), (String) headers.get("user-agent"));
      Map<?, ?> body = (Map<?, ?>) Json.parse((String) request.get("body"));
      assertEquals(Collections.singleton("text"), body.keySet());
      if (segments == null) {
        assertEquals(text, body.get("text"));
      } else {
        String segment = (String) body.get("text");
        assertTrue(index < segments.size(), "more requests than segments");
        assertEquals(((Double) segments.get(index)).intValue(), segment.length(), "segment " + index);
        sent.append(segment);
      }
    }
    if (segments != null) {
      assertEquals(segments.size(), requests.size());
      assertTrue(text.startsWith(sent.toString()), "the segments are not the start of the text");
    }
    Map<?, ?> request = (Map<?, ?>) expect.get("request");
    if (request != null && request.containsKey("authorization")) {
      Map<?, ?> headers = (Map<?, ?>) ((Map<?, ?>) requests.get(0)).get("headers");
      assertEquals(request.get("authorization"), headers.get("authorization"));
    }
  }

  private static List<Map<String, Object>> details(List<ErrorDetail> details) {
    if (details == null) return null;
    List<Map<String, Object>> result = new ArrayList<>();
    for (ErrorDetail detail : details) {
      Map<String, Object> fields = new LinkedHashMap<>();
      fields.put("path", detail.getPath());
      fields.put("message", detail.getMessage());
      result.add(fields);
    }
    return result;
  }
}

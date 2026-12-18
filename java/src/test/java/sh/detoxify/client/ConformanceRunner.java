package sh.detoxify.client;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.ServerSocket;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.regex.Pattern;

/**
 * Plays one case of conformance/cases.json against this client. The rules for a runner are at
 * the top of that file.
 *
 * <p>It uses no test framework and nothing Android lacks, because two things run it: {@link
 * ConformanceTest} here, and the instrumented test in {@code android-test}, on a device.
 */
final class ConformanceRunner {
  private ConformanceRunner() {}

  private static void fail(String message) {
    throw new AssertionError(message);
  }

  private static void assertTrue(boolean condition) {
    assertTrue(condition, "expected true");
  }

  private static void assertTrue(boolean condition, String message) {
    if (!condition) fail(message);
  }

  private static void assertFalse(boolean condition) {
    assertFalse(condition, "expected false");
  }

  private static void assertFalse(boolean condition, String message) {
    if (condition) fail(message);
  }

  private static void assertNotNull(Object value, String message) {
    if (value == null) fail(message);
  }

  private static void assertEquals(Object expected, Object actual) {
    assertEquals(expected, actual, "not equal");
  }

  private static void assertEquals(Object expected, Object actual, String message) {
    if (!Objects.equals(expected, actual)) {
      fail(message + ": expected <" + expected + "> but was <" + actual + ">");
    }
  }

  private static void assertEquals(double expected, double actual, double delta) {
    if (Math.abs(expected - actual) > delta) {
      fail("expected <" + expected + "> but was <" + actual + ">");
    }
  }

  private static int closedPort() throws Exception {
    try (ServerSocket socket = new ServerSocket(0)) {
      return socket.getLocalPort();
    }
  }

  /** A case's text: its text, then each of its repeat runs. */
  private static String textOf(Map<?, ?> entry) {
    // A case that mints has params in place of text.
    StringBuilder text = new StringBuilder(entry.get("text") == null ? "" : (String) entry.get("text"));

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
        // A score the model does not return is not listed, and is null here as in the client.
        Scores.of(
            (Double) scores.get("toxicity"),
            (Double) scores.get("severe_toxicity"),
            (Double) scores.get("obscene"),
            (Double) scores.get("threat"),
            (Double) scores.get("insult"),
            (Double) scores.get("identity_attack"),
            (Double) scores.get("sexual_explicit")));
  }

  private static PublishableKeyOptions optionsOf(Map<?, ?> params) {
    PublishableKeyOptions.Builder options = PublishableKeyOptions.builder();

    if (params.containsKey("expiresIn")) {
      options.expiresIn(Duration.ofSeconds(((Double) params.get("expiresIn")).longValue()));
    }
    if (params.containsKey("allowedOrigins")) {
      List<String> origins = new ArrayList<>();
      for (Object origin : (List<?>) params.get("allowedOrigins")) origins.add((String) origin);
      options.allowedOrigins(origins);
    }
    if (params.containsKey("deviceKey")) options.deviceKey((String) params.get("deviceKey"));
    if (params.containsKey("maxUnits")) options.maxUnits(((Double) params.get("maxUnits")).longValue());
    if (params.containsKey("label")) options.label((String) params.get("label"));
    return options.build();
  }

  /** A minted key in the cases' own terms, as parsing expect.publishableKey gives them. */
  private static Map<String, Object> fieldsOf(PublishableKey key) {
    Map<String, Object> fields = new LinkedHashMap<>();
    fields.put("id", key.getId());
    fields.put("key", key.getKey());
    fields.put("expiresAt", key.getExpiresAt());
    fields.put("allowedOrigins", key.getAllowedOrigins());
    fields.put("deviceKey", key.getDeviceKey());
    fields.put("maxUnits", key.getMaxUnits() == null ? null : key.getMaxUnits().doubleValue());
    fields.put("label", key.getLabel());
    return fields;
  }

  /** A request to the server about a case, not part of it; the response's body. */
  static String control(String serverUrl, String method, String path) throws Exception {
    HttpURLConnection connection = (HttpURLConnection) new URL(serverUrl + path).openConnection();

    try {
      connection.setRequestMethod(method);
      ByteArrayOutputStream body = new ByteArrayOutputStream();
      byte[] buffer = new byte[8192];

      try (InputStream in = connection.getInputStream()) {
        for (int count; (count = in.read(buffer)) != -1; ) body.write(buffer, 0, count);
      }
      return new String(body.toByteArray(), StandardCharsets.UTF_8);
    } finally {
      connection.disconnect();
    }
  }

  /**
   * Plays one case and throws an {@link AssertionError} where the client did not do as it says.
   *
   * @param transport the transport to force, or null for the runtime's own
   */
  static void play(
      Map<?, ?> cases, String serverUrl, Map<?, ?> entry, boolean async, Transport transport)
      throws Exception {
    String name = (String) entry.get("name");
    Map<?, ?> client = (Map<?, ?>) entry.get("client");
    Map<?, ?> expect = (Map<?, ?>) entry.get("expect");
    Map<?, ?> env = entry.get("env") == null ? Collections.emptyMap() : (Map<?, ?>) entry.get("env");
    String method = entry.get("method") == null ? "analyze" : (String) entry.get("method");
    List<String> secrets = new ArrayList<>();
    secrets.add((String) cases.get("apiKey"));
    if (client.get("publishableKey") != null) secrets.add((String) client.get("publishableKey"));
    List<?> keys = (List<?>) client.get("publishableKeys");
    if (keys != null) for (Object key : keys) secrets.add((String) key);
    AtomicInteger keyFetches = new AtomicInteger();
    DeviceKey deviceKey = Boolean.TRUE.equals(client.get("deviceKey")) ? DeviceKey.generate() : null;
    List<Double> delays = Collections.synchronizedList(new ArrayList<>());

    control(serverUrl, "DELETE", "/_requests/" + name);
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
    if (transport != null) builder.transport(transport);
    // A case without a mode means server mode, which is said, because it is not what a client
    // left to itself chooses on Android. With a publishable key the client must work it out.
    if (client.containsKey("mode")) {
      builder.mode("client".equals(client.get("mode")) ? Mode.CLIENT : Mode.SERVER);
    } else if (keys == null && !client.containsKey("publishableKey")) {
      builder.mode(Mode.SERVER);
    }
    if (client.containsKey("apiKey")) builder.apiKey((String) client.get("apiKey"));
    if (keys != null) {
      builder.publishableKey(
          () -> (String) keys.get(Math.min(keyFetches.getAndIncrement(), keys.size() - 1)));
    } else if (client.containsKey("publishableKey")) {
      builder.publishableKey((String) client.get("publishableKey"));
    }
    if (deviceKey != null) builder.deviceKey(deviceKey);
    if (client.containsKey("maxRetries")) builder.maxRetries(((Double) client.get("maxRetries")).intValue());
    if (client.containsKey("timeoutMs")) {
      builder.timeout(Duration.ofMillis(((Double) client.get("timeoutMs")).longValue()));
    }
    if (client.containsKey("splitLongTexts")) {
      builder.splitLongTexts((Boolean) client.get("splitLongTexts"));
    }
    if (client.containsKey("model")) builder.model((String) client.get("model"));
    Map<?, ?> call = (Map<?, ?>) entry.get("call");
    // A case with no call options plays the methods that take none.
    AnalyzeOptions options =
        call == null ? null : AnalyzeOptions.model((String) call.get("model"));
    // The model in force: the call's, else the client's, else none, and then none is sent.
    String model =
        call != null && call.get("model") != null
            ? (String) call.get("model")
            : (String) client.get("model");
    String text = textOf(entry);
    // What the call returned: a result from analyze, a list of them from analyzeSegments, a
    // key from createPublishableKey.
    Object result = null;
    DetoxifyException error = null;

    try {
      // Making the client is part of the case: a setup the client refuses is its outcome.
      Detoxify detoxify = builder.build();

      if ("createPublishableKey".equals(method)) {
        PublishableKeyOptions params = optionsOf((Map<?, ?>) entry.get("params"));
        result =
            async
                ? detoxify.createPublishableKeyAsync(params).join()
                : detoxify.createPublishableKey(params);
      } else if ("analyzeSegments".equals(method)) {
        if (options == null) {
          result = async ? detoxify.analyzeSegmentsAsync(text).join() : detoxify.analyzeSegments(text);
        } else {
          result =
              async
                  ? detoxify.analyzeSegmentsAsync(text, options).join()
                  : detoxify.analyzeSegments(text, options);
        }
      } else if (options == null) {
        result = async ? detoxify.analyzeAsync(text).join() : detoxify.analyze(text);
      } else {
        result =
            async ? detoxify.analyzeAsync(text, options).join() : detoxify.analyze(text, options);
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
    } else if (expect.containsKey("publishableKey")) {
      if (error != null) fail("expected a publishable key, got " + error);
      assertEquals(expect.get("publishableKey"), fieldsOf((PublishableKey) result));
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
      for (String secret : secrets) {
        assertFalse(error.toString().contains(secret));
        assertFalse(String.valueOf(error.getMessage()).contains(secret));
      }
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

    List<?> requests = (List<?>) Json.parse(control(serverUrl, "GET", "/_requests/" + name));
    if (expect.get("attempts") != null) {
      assertEquals(((Double) expect.get("attempts")).intValue(), requests.size());
    }
    Pattern userAgent = Pattern.compile((String) cases.get("userAgent"));
    List<?> segments = (List<?>) expect.get("segments");
    List<?> models = (List<?>) expect.get("models");
    StringBuilder sent = new StringBuilder();
    for (int index = 0; index < requests.size(); index++) {
      Map<?, ?> request = (Map<?, ?>) requests.get(index);
      Map<?, ?> headers = (Map<?, ?>) request.get("headers");
      assertEquals("POST", request.get("method"));
      assertTrue(((String) headers.get("content-type")).startsWith("application/json"));
      assertTrue(userAgent.matcher((String) headers.get("user-agent")).find(), (String) headers.get("user-agent"));
      Map<?, ?> body = (Map<?, ?>) Json.parse((String) request.get("body"));
      if ("createPublishableKey".equals(method)) {
        Map<?, ?> wanted = (Map<?, ?>) expect.get("request");
        assertEquals("/v1/publishable-keys", request.get("path"));
        assertEquals(
            wanted != null && wanted.containsKey("body") ? wanted.get("body") : Collections.emptyMap(),
            body);
        continue;
      }
      assertEquals("/v1/analyze", request.get("path"));
      assertEquals(
          model == null
              ? Collections.singleton("text")
              : new HashSet<>(Arrays.asList("text", "model")),
          body.keySet());
      if (models == null) {
        assertEquals(model, body.get("model"), "model of request " + index);
      } else {
        assertTrue(index < models.size(), "more requests than models");
        assertEquals(models.get(index), body.get("model"), "model of request " + index);
      }
      if (segments == null) {
        assertEquals(text, body.get("text"));
      } else {
        String segment = (String) body.get("text");
        assertTrue(index < segments.size(), "more requests than segments");
        assertEquals(((Double) segments.get(index)).intValue(), segment.length(), "segment " + index);
        sent.append(segment);
      }
    }
    if (models != null && !"createPublishableKey".equals(method)) {
      assertEquals(models.size(), requests.size(), "requests for the models listed");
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
    if (expect.containsKey("keyFetches")) {
      assertEquals(((Double) expect.get("keyFetches")).intValue(), keyFetches.get());
    }
    if (expect.containsKey("authorizations")) {
      List<Object> sentWith = new ArrayList<>();
      for (Object each : requests) {
        sentWith.add(((Map<?, ?>) ((Map<?, ?>) each).get("headers")).get("authorization"));
      }
      assertEquals(expect.get("authorizations"), sentWith);
    }
    if (!expect.containsKey("deviceProofs")) {
      for (Object each : requests) {
        assertFalse(((Map<?, ?>) ((Map<?, ?>) each).get("headers")).containsKey("dpop"), "an unasked-for DPoP header");
      }
    } else {
      assertEquals(((Double) expect.get("deviceProofs")).intValue(), requests.size());
      Set<Object> ids = new HashSet<>();
      for (Object each : requests) {
        Map<?, ?> proof = (Map<?, ?>) ((Map<?, ?>) each).get("deviceProof");
        assertNotNull(proof, "a request without a DPoP header");
        assertEquals(Boolean.TRUE, proof.get("valid"), String.valueOf(proof.get("problem")));
        assertEquals(deviceKey.thumbprint(), proof.get("thumbprint"));
        ids.add(proof.get("jti"));
      }
      assertEquals(requests.size(), ids.size(), "each proof needs a jti of its own");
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

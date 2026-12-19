package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.stream.Stream;
import org.junit.jupiter.api.DynamicTest;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestFactory;

/**
 * conformance/webhooks.json is what every client must do with no request: a result's id, and
 * checking a delivery. This client is checked against every vector in it.
 */
class WebhooksTest {
  private static final Map<?, ?> VECTORS = vectors();

  private static Map<?, ?> vectors() {
    try {
      return (Map<?, ?>)
          Json.parse(
              new String(
                  Files.readAllBytes(Paths.get("..", "conformance", "webhooks.json")),
                  StandardCharsets.UTF_8));
    } catch (IOException e) {
      throw new IllegalStateException(e);
    }
  }

  private static List<Map<?, ?>> list(String name) {
    List<Map<?, ?>> entries = new ArrayList<>();

    for (Object each : (List<?>) VECTORS.get(name)) entries.add((Map<?, ?>) each);
    return entries;
  }

  @SuppressWarnings("unchecked")
  private static Map<String, String> headersOf(Map<?, ?> vector) {
    return (Map<String, String>) vector.get("headers");
  }

  private static Instant at(Map<?, ?> vector) {
    return Instant.ofEpochSecond(((Double) vector.get("now")).longValue());
  }

  private static Duration toleranceOf(Map<?, ?> vector) {
    Object seconds = vector.get("toleranceSeconds");

    return seconds == null ? null : Duration.ofSeconds(((Double) seconds).longValue());
  }

  /** The event a vector expects, as the client holds one. */
  private static WebhookEvent eventOf(Map<?, ?> expected) {
    Map<?, ?> result = (Map<?, ?>) expected.get("result");
    Map<?, ?> error = (Map<?, ?>) expected.get("error");

    return new WebhookEvent(
        (String) expected.get("id"),
        (String) expected.get("type"),
        (String) expected.get("created"),
        (String) expected.get("environment"),
        (String) expected.get("resultId"),
        result == null ? null : Detoxify.readResult(result),
        error == null
            ? null
            : new ResultError((String) error.get("code"), (String) error.get("message")));
  }

  @Test
  void carriesTheApisWhitespace() {
    List<?> whitespace = (List<?>) VECTORS.get("whitespace");

    assertEquals(25, whitespace.size());
    for (Object each : whitespace) {
      char c = (char) ((Double) each).intValue();

      assertEquals("a b", Webhooks.cleaned("a" + c + c + "b"), "U+" + Integer.toHexString(c));
      assertEquals("ab", Webhooks.cleaned(c + "ab" + c), "U+" + Integer.toHexString(c));
    }
    // And nothing else: these are whitespace to Java, or to other languages, not to the API.
    for (char c : new char[] {0x1c, 0x1f, 0x85, 0x180e, 0x200b, 0x2060}) {
      assertEquals("a" + c + "b", Webhooks.cleaned("a" + c + "b"), "U+" + Integer.toHexString(c));
    }
  }

  @TestFactory
  Stream<DynamicTest> resultIds() {
    return list("resultIds").stream()
        .map(
            vector ->
                DynamicTest.dynamicTest(
                    (String) vector.get("name"),
                    () -> {
                      String text = (String) vector.get("text");
                      String model = (String) vector.get("model");

                      assertEquals(vector.get("id"), Webhooks.resultId(text, model));
                      if (model == null) assertEquals(vector.get("id"), Webhooks.resultId(text));
                    }));
  }

  @Test
  void aResultIdTakesOnlyAText() {
    assertThrows(NullPointerException.class, () -> Webhooks.resultId(null));
  }

  @TestFactory
  Stream<DynamicTest> signatures() {
    List<Map<?, ?>> vectors = list("signatures");

    return vectors.stream()
        .map(
            vector ->
                DynamicTest.dynamicTest(
                    "signature " + vectors.indexOf(vector),
                    () -> {
                      String secret = (String) vector.get("secret");
                      String id = (String) vector.get("id");
                      String timestamp = String.valueOf(((Double) vector.get("timestamp")).longValue());
                      String body = (String) vector.get("body");
                      Map<String, String> headers = new LinkedHashMap<>();

                      assertEquals(
                          vector.get("signature"),
                          Webhooks.signatureOf(
                              secret, id, timestamp, body.getBytes(StandardCharsets.UTF_8)));
                      headers.put("webhook-id", id);
                      headers.put("webhook-timestamp", timestamp);
                      headers.put("webhook-signature", (String) vector.get("signature"));
                      // Genuine: whether it is also an event is the body's affair.
                      try {
                        Webhooks.verify(
                            secret,
                            headers,
                            body,
                            null,
                            Instant.ofEpochSecond(Long.parseLong(timestamp)));
                      } catch (DetoxifyException e) {
                        assertTrue(e.getMessage().contains("is not an event"), e.getMessage());
                      }
                    }));
  }

  @TestFactory
  Stream<DynamicTest> verifications() {
    return list("verifications").stream()
        .map(
            vector ->
                DynamicTest.dynamicTest(
                    (String) vector.get("name"),
                    () -> {
                      String secret = (String) vector.get("secret");
                      String body = (String) vector.get("body");

                      if (Boolean.TRUE.equals(vector.get("valid"))) {
                        WebhookEvent expected = eventOf((Map<?, ?>) vector.get("event"));

                        assertEquals(
                            expected,
                            Webhooks.verify(
                                secret, headersOf(vector), body, toleranceOf(vector), at(vector)));
                        // The body as bytes, as a server that has not decoded it holds it.
                        assertEquals(
                            expected,
                            Webhooks.verify(
                                secret,
                                headersOf(vector),
                                body.getBytes(StandardCharsets.UTF_8),
                                toleranceOf(vector),
                                at(vector)));
                        return;
                      }
                      for (boolean bytes : new boolean[] {false, true}) {
                        DetoxifyException error =
                            assertThrows(
                                DetoxifyException.class,
                                () -> {
                                  if (bytes) {
                                    Webhooks.verify(
                                        secret,
                                        headersOf(vector),
                                        body.getBytes(StandardCharsets.UTF_8),
                                        toleranceOf(vector),
                                        at(vector));
                                  } else {
                                    Webhooks.verify(
                                        secret, headersOf(vector), body, toleranceOf(vector), at(vector));
                                  }
                                });
                        String timestamp = headersOf(vector).get("webhook-timestamp");
                        String id = headersOf(vector).get("webhook-id");

                        assertEquals(DetoxifyException.class, error.getClass());
                        assertEquals("invalid_webhook", error.getCode());
                        assertNull(error.getStatus());
                        // Nothing an attacker could use, or a log should not hold.
                        assertFalse(error.toString().contains(secret));
                        if (id != null && timestamp != null) {
                          assertFalse(
                              error
                                  .toString()
                                  .contains(
                                      Webhooks.signatureOf(
                                              secret,
                                              id,
                                              timestamp,
                                              body.getBytes(StandardCharsets.UTF_8))
                                          .substring(3)));
                        }
                      }
                    }));
  }

  @Test
  void takesHeadersAsAServerHoldsThemAListForEachName() {
    Map<?, ?> vector = list("verifications").get(0);
    Map<String, List<String>> lists = new LinkedHashMap<>();
    Map<String, String[]> arrays = new LinkedHashMap<>();

    // As HttpHeaders.map() and HttpExchange.getRequestHeaders() are: names in another case too.
    headersOf(vector)
        .forEach(
            (name, value) -> {
              lists.put(name.toUpperCase(), Collections.singletonList(value));
              arrays.put(name, new String[] {value});
            });
    lists.put("x-empty", Collections.emptyList());
    WebhookEvent expected = eventOf((Map<?, ?>) vector.get("event"));
    String secret = (String) vector.get("secret");
    String body = (String) vector.get("body");

    assertEquals(expected, Webhooks.verify(secret, lists, body, null, at(vector)));
    assertEquals(expected, Webhooks.verify(secret, arrays, body, null, at(vector)));
    assertEquals("analysis.completed", expected.getType());
    assertEquals(0.0007, expected.getResult().getScores().getToxicity());
    assertNull(expected.getError());
  }

  @Test
  void usesTheClockWhenNotToldTheTimeSoAnOldDeliveryIsRefused() {
    // A delivery signed now is good by the clock; the vectors' own, long ago or far ahead, is not.
    String secret = "whsec_test";
    String body =
        "{\"id\":\"dlv_1\",\"type\":\"analysis.failed\",\"created\":\"2027-01-01T12:00:00.000Z\","
            + "\"environment\":\"development\",\"result_id\":\"abc\","
            + "\"error\":{\"code\":\"analysis_timeout\",\"message\":\"Too slow.\"}}";
    String now = String.valueOf(Instant.now().getEpochSecond());
    String old = String.valueOf(Instant.now().getEpochSecond() - 301);
    Map<String, String> headers = new LinkedHashMap<>();

    headers.put("Webhook-Id", "dlv_1");
    headers.put("Webhook-Timestamp", now);
    headers.put(
        "Webhook-Signature",
        Webhooks.signatureOf(secret, "dlv_1", now, body.getBytes(StandardCharsets.UTF_8)));
    WebhookEvent event = Webhooks.verify(secret, headers, body);

    assertEquals(new ResultError("analysis_timeout", "Too slow."), event.getError());
    assertEquals("abc", event.getResultId());
    assertNull(event.getResult());
    assertEquals(event, Webhooks.verify(secret, headers, body.getBytes(StandardCharsets.UTF_8)));

    headers.put("Webhook-Timestamp", old);
    headers.put(
        "Webhook-Signature",
        Webhooks.signatureOf(secret, "dlv_1", old, body.getBytes(StandardCharsets.UTF_8)));
    DetoxifyException error =
        assertThrows(DetoxifyException.class, () -> Webhooks.verify(secret, headers, body));

    assertEquals("invalid_webhook", error.getCode());
    assertTrue(error.getMessage().contains("timestamp"), error.getMessage());

    Map<?, ?> vector = list("verifications").get(0);

    assertEquals(
        "invalid_webhook",
        assertThrows(
                DetoxifyException.class,
                () ->
                    Webhooks.verify(
                        (String) vector.get("secret"), headersOf(vector), (String) vector.get("body")))
            .getCode());
  }

  @Test
  void refusesATimestampOfAnyLengthWithoutFailingOnIt() {
    Map<String, String> headers = new LinkedHashMap<>();

    headers.put("webhook-id", "dlv_1");
    headers.put("webhook-timestamp", "99999999999999999999999999999999");
    headers.put("webhook-signature", "v1=00");
    assertEquals(
        "invalid_webhook",
        assertThrows(DetoxifyException.class, () -> Webhooks.verify("whsec_test", headers, "{}"))
            .getCode());
  }

  @Test
  void refusesToCheckAnythingWithoutASecret() {
    Map<?, ?> vector = list("verifications").get(0);

    for (String secret : new String[] {"", null}) {
      DetoxifyException error =
          assertThrows(
              DetoxifyException.class,
              () ->
                  Webhooks.verify(
                      secret, headersOf(vector), (String) vector.get("body"), null, at(vector)));

      assertEquals("invalid_configuration", error.getCode());
      assertNull(error.getStatus());
    }
  }
}

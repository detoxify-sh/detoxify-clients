package sh.detoxify.client;

import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.time.Duration;
import java.time.Instant;
import java.util.Iterator;
import java.util.Map;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * What an asynchronous call needs that is not a request: the id a text's result has, and
 * checking that a webhook's delivery is genuine. Neither needs a client, a key or a mode.
 *
 * <pre>{@code
 * WebhookEvent event = Webhooks.verify(secret, headers, body); // the body as it arrived
 * String id = Webhooks.resultId(text);
 * }</pre>
 */
public final class Webhooks {
  /** How far a delivery's timestamp may be from now unless told otherwise. */
  public static final Duration DEFAULT_TOLERANCE = Duration.ofSeconds(300);

  /**
   * The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
   * here and not left to {@link Character#isWhitespace(char)} or {@link String#trim()}, so that
   * it is the same list every client carries.
   */
  private static final char[] WHITESPACE = {
    0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x20, 0xa0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004,
    0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff
  };

  private static final char[] HEX = "0123456789abcdef".toCharArray();

  /** A timestamp of more digits than this is further from now than any tolerance. */
  private static final int MOST_TIMESTAMP_DIGITS = 15;

  private Webhooks() {}

  private static boolean whitespace(char c) {
    for (char each : WHITESPACE) {
      if (each == c) return true;
    }
    return false;
  }

  /**
   * A text as the API cleans it before it measures, scores or names it: no whitespace at either
   * end, and each run of whitespace inside as one space.
   */
  static String cleaned(String text) {
    StringBuilder out = new StringBuilder(text.length());
    boolean pending = false;

    // Every whitespace code point is in the basic plane, so chars will do.
    for (int i = 0; i < text.length(); i++) {
      char c = text.charAt(i);

      if (whitespace(c)) {
        pending = out.length() > 0;
      } else {
        if (pending) out.append(' ');
        out.append(c);
        pending = false;
      }
    }
    return out.toString();
  }

  private static String hex(byte[] bytes) {
    char[] out = new char[bytes.length * 2];

    for (int i = 0; i < bytes.length; i++) {
      out[2 * i] = HEX[(bytes[i] >> 4) & 0xf];
      out[2 * i + 1] = HEX[bytes[i] & 0xf];
    }
    return new String(out);
  }

  /**
   * The id the result of scoring {@code text} with the default model ({@code original}) has:
   * see {@link #resultId(String, String)}.
   */
  public static String resultId(String text) {
    return resultId(text, null);
  }

  /**
   * The id the result of scoring {@code text} with {@code model} has: what {@link
   * Detoxify#submit(String, String, AnalyzeOptions)} answers with for them, computed here
   * without a request. With it you can tell which text a webhook's delivery is about without
   * keeping the ids you were given.
   *
   * <p>It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API
   * cleans it. A null model is the default model ({@code original}).
   */
  public static String resultId(String text, String model) {
    if (text == null) throw new NullPointerException("resultId() takes the text.");
    try {
      MessageDigest digest = MessageDigest.getInstance("SHA-256");

      digest.update((model == null ? Detoxify.DEFAULT_MODEL : model).getBytes(StandardCharsets.UTF_8));
      digest.update((byte) 0);
      return hex(digest.digest(cleaned(text).getBytes(StandardCharsets.UTF_8)));
    } catch (GeneralSecurityException e) {
      // Every Java runtime has SHA-256.
      throw new IllegalStateException(e);
    }
  }

  /**
   * Checks that a request to your webhook came from us, and returns what it says.
   *
   * <p>{@code secret} is the webhook's secret ({@code whsec_…}), as the console showed it.
   * {@code headers} are the request's: a map from each name, in any case, to its value, which
   * may be a string, or a list or an array of strings whose first is used (so {@code
   * HttpHeaders.map()} and {@code HttpExchange.getRequestHeaders()} can be passed as they are).
   * {@code body} is the request's body exactly as it arrived, before any JSON parsing: a body
   * parsed and written out again is not the body that was signed.
   *
   * <p>A delivery may be up to {@link #DEFAULT_TOLERANCE} old.
   *
   * @throws DetoxifyException with the code {@code invalid_webhook} if the signature is not
   *     ours, the delivery is older than the tolerance (someone sending an old one again), or
   *     the body is not an event. Answer those with a 400, and anything this returns with a
   *     2xx.
   */
  public static WebhookEvent verify(String secret, Map<String, ?> headers, String body) {
    return verify(secret, headers, body, null, null);
  }

  /**
   * As {@link #verify(String, Map, String)}, for a body held as the bytes that arrived, which
   * are what was signed.
   *
   * @throws DetoxifyException with the code {@code invalid_webhook}
   */
  public static WebhookEvent verify(String secret, Map<String, ?> headers, byte[] body) {
    return verify(secret, headers, body, null, null);
  }

  /**
   * As {@link #verify(String, Map, String)}, saying how far the delivery's timestamp may be
   * from now ({@code tolerance}; null is {@link #DEFAULT_TOLERANCE}) and what now is ({@code
   * now}, for tests; null is the clock).
   *
   * @throws DetoxifyException with the code {@code invalid_webhook}
   */
  public static WebhookEvent verify(
      String secret, Map<String, ?> headers, String body, Duration tolerance, Instant now) {
    if (body == null) throw new NullPointerException("verify() takes the request's body.");
    return verify(secret, headers, body.getBytes(StandardCharsets.UTF_8), tolerance, now);
  }

  /**
   * As {@link #verify(String, Map, byte[])}, saying how far the delivery's timestamp may be
   * from now ({@code tolerance}; null is {@link #DEFAULT_TOLERANCE}) and what now is ({@code
   * now}, for tests; null is the clock).
   *
   * @throws DetoxifyException with the code {@code invalid_webhook}
   */
  public static WebhookEvent verify(
      String secret, Map<String, ?> headers, byte[] body, Duration tolerance, Instant now) {
    if (headers == null) throw new NullPointerException("verify() takes the request's headers.");
    if (body == null) throw new NullPointerException("verify() takes the request's body.");
    if (secret == null || secret.isEmpty()) {
      throw new DetoxifyException(
          "verify() needs the webhook's secret (whsec_…).",
          "invalid_configuration",
          null,
          null,
          null,
          null,
          null);
    }
    String id = header(headers, "webhook-id");
    String timestamp = header(headers, "webhook-timestamp");
    String signature = header(headers, "webhook-signature");

    if (id == null || timestamp == null || signature == null) {
      throw invalid("a webhook-id, webhook-timestamp or webhook-signature header is missing");
    }
    if (!digits(timestamp)) throw invalid("its timestamp is not a whole number");
    long present = (now == null ? Instant.now() : now).getEpochSecond();
    long allowed = (tolerance == null ? DEFAULT_TOLERANCE : tolerance).getSeconds();

    if (timestamp.length() > MOST_TIMESTAMP_DIGITS
        || Math.abs(present - Long.parseLong(timestamp)) > allowed) {
      throw invalid("its timestamp is too far from now");
    }
    byte[] expected = signatureOf(secret, id, timestamp, body).getBytes(StandardCharsets.UTF_8);
    boolean genuine = false;
    boolean versioned = false;

    // Every entry is compared, and each in constant time, so the time taken says nothing of
    // which entry matched or where one differed.
    for (String entry : signature.split(" ")) {
      if (!entry.startsWith("v1=")) continue;
      versioned = true;
      if (MessageDigest.isEqual(expected, entry.getBytes(StandardCharsets.UTF_8))) genuine = true;
    }
    if (!versioned) throw invalid("its signature header has no v1 signature");
    if (!genuine) throw invalid("its signature does not match");
    WebhookEvent event = readEvent(new String(body, StandardCharsets.UTF_8));

    if (event == null) throw invalid("its body is not an event");
    return event;
  }

  /** What we sign a delivery with: {@code v1=} and the HMAC-SHA256 of id, timestamp and body. */
  static String signatureOf(String secret, String id, String timestamp, byte[] body) {
    try {
      Mac mac = Mac.getInstance("HmacSHA256");

      mac.init(new SecretKeySpec(secret.getBytes(StandardCharsets.UTF_8), "HmacSHA256"));
      mac.update((id + "." + timestamp + ".").getBytes(StandardCharsets.UTF_8));
      return "v1=" + hex(mac.doFinal(body));
    } catch (GeneralSecurityException e) {
      // Every Java runtime has HmacSHA256, and a secret that is not empty is a key for it.
      throw new IllegalStateException(e);
    }
  }

  private static DetoxifyException invalid(String message) {
    return new DetoxifyException(
        "This is not a genuine webhook delivery: " + message + ".",
        "invalid_webhook",
        null,
        null,
        null,
        null,
        null);
  }

  /** Decimal digits only, and at least one: no sign, no point, no digits of another script. */
  private static boolean digits(String value) {
    if (value.isEmpty()) return false;
    for (int i = 0; i < value.length(); i++) {
      if (value.charAt(i) < '0' || value.charAt(i) > '9') return false;
    }
    return true;
  }

  /** A header's value, its name in whatever case it was given; null when it is not there. */
  private static String header(Map<String, ?> headers, String name) {
    for (Map.Entry<String, ?> entry : headers.entrySet()) {
      if (entry.getKey() == null || !entry.getKey().equalsIgnoreCase(name)) continue;
      Object value = entry.getValue();

      // A header sent more than once is a list in most servers: its first value.
      if (value instanceof Iterable) {
        Iterator<?> values = ((Iterable<?>) value).iterator();

        value = values.hasNext() ? values.next() : null;
      } else if (value instanceof Object[]) {
        value = ((Object[]) value).length > 0 ? ((Object[]) value)[0] : null;
      }
      if (value instanceof String) return (String) value;
    }
    return null;
  }

  /** The event a delivery's body holds, or null when it is not one. */
  private static WebhookEvent readEvent(String body) {
    Object json;

    try {
      json = Json.parse(body);
    } catch (IllegalArgumentException e) {
      return null;
    }
    if (!(json instanceof Map)) return null;
    Map<?, ?> fields = (Map<?, ?>) json;
    Object id = fields.get("id");
    Object type = fields.get("type");
    Object created = fields.get("created");
    Object environment = fields.get("environment");
    Object resultId = fields.get("result_id");

    if (!(id instanceof String)
        || !(type instanceof String)
        || !(created instanceof String)
        || !(environment instanceof String)
        || !(resultId instanceof String)) {
      return null;
    }
    return new WebhookEvent(
        (String) id,
        (String) type,
        (String) created,
        (String) environment,
        (String) resultId,
        Detoxify.readResult(fields.get("result")),
        ResultError.read(fields.get("error")));
  }
}

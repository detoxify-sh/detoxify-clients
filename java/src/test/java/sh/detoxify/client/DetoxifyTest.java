package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.time.ZonedDateTime;
import java.time.format.DateTimeFormatter;
import java.util.Arrays;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

class DetoxifyTest {
  @Test
  void defaultsToProductionAndTrimsATrailingSlash() {
    assertEquals("https://api.detoxify.sh", Detoxify.builder().apiKey(null).build().getBaseUrl());
    assertEquals(
        "https://api.example.test",
        Detoxify.builder().apiKey(null).baseUrl("https://api.example.test/").build().getBaseUrl());
  }

  @Test
  void neverShowsItsKey() {
    assertFalse(Detoxify.builder().apiKey("dtx_secret").build().toString().contains("dtx_secret"));
  }

  @Test
  void refusesNull() {
    assertThrows(NullPointerException.class, () -> Detoxify.builder().apiKey(null).build().analyze(null));
  }

  @Test
  void readsRetryAfterAsAnHttpDateToo() {
    String later = DateTimeFormatter.RFC_1123_DATE_TIME.format(ZonedDateTime.now().plusSeconds(5));
    int seconds = Detoxify.parseRetryAfter(later);
    assertTrue(seconds >= 4 && seconds <= 6, "seconds " + seconds);
    assertEquals(Integer.valueOf(7), Detoxify.parseRetryAfter(" 7 "));
    assertEquals(null, Detoxify.parseRetryAfter("soon"));
  }

  @Test
  void jsonRoundTripsEveryKindOfCharacter() {
    String text = "Ça va? 你好 👋🏽 line\u2028sep \"quoted\" \\ back\nslash\ttab\u0001";
    Map<?, ?> parsed = (Map<?, ?>) Json.parse("{\"text\":" + Json.quote(text) + "}");
    assertEquals(text, parsed.get("text"));
    assertEquals(Arrays.asList(1.5, true, null, "\u00e9"), Json.parse("[1.5e0, true, null, \"\\u00e9\"]"));
    assertThrows(IllegalArgumentException.class, () -> Json.parse("{\"a\": 1,}"));
    assertThrows(IllegalArgumentException.class, () -> Json.parse("<html>"));
  }

  @Test
  void theVersionIsThePoms() throws Exception {
    String pom = new String(Files.readAllBytes(Paths.get("pom.xml")), StandardCharsets.UTF_8);
    Matcher version = Pattern.compile("<artifactId>detoxify-client</artifactId>\\s*<version>([^<]+)</version>").matcher(pom);
    assertTrue(version.find());
    assertEquals(version.group(1), Detoxify.VERSION);
  }
}

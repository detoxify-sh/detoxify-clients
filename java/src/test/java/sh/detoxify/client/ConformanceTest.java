package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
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
    Map<String, Double> lengths = new TreeMap<>();

    Detoxify.MAX_TEXT_LENGTHS.forEach((model, length) -> lengths.put(model, length.doubleValue()));
    assertEquals(cases.get("maxTextLengths"), lengths);
  }

  @TestFactory
  Stream<DynamicTest> blocking() {
    return tests(false, false);
  }

  @TestFactory
  Stream<DynamicTest> async() {
    return tests(true, false);
  }

  // Every case again through the transport Android uses, which no Java runtime here would
  // otherwise choose.
  @TestFactory
  Stream<DynamicTest> blockingAsOnAndroid() {
    return tests(false, true);
  }

  @TestFactory
  Stream<DynamicTest> asyncAsOnAndroid() {
    return tests(true, true);
  }

  private Stream<DynamicTest> tests(boolean async, boolean urlConnection) {
    return ((List<?>) cases.get("cases"))
        .stream().map(entry -> (Map<?, ?>) entry)
            .map(
                entry ->
                    DynamicTest.dynamicTest(
                        (String) entry.get("name"), () ->
                            ConformanceRunner.play(
                                cases,
                                serverUrl,
                                entry,
                                async,
                                urlConnection ? new UrlConnectionTransport() : null)));
  }

}

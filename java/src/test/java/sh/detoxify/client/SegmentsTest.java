package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** How a long text is cut, and what the client does with one, against a server that records texts. */
class SegmentsTest {
  private static final String LONG = "First part. ".repeat(1_500) + "Second part. ".repeat(1_000);

  private HttpServer server;
  private final List<String> sent = Collections.synchronizedList(new ArrayList<>());
  /** The scores to answer with in turn; the last repeats. */
  private volatile List<Scores> answers = Arrays.asList(scores(0.9, 0.2), scores(0.3, 0.7));

  private static Scores scores(double toxicity, double insult) {
    return new Scores(toxicity, 0.1, 0.1, 0.1, insult, 0.1);
  }

  private static AnalyzeResult result(double toxicity, double insult) {
    return new AnalyzeResult("original", scores(toxicity, insult));
  }

  @BeforeEach
  void start() throws IOException {
    server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
    server.createContext(
        "/v1/analyze",
        exchange -> {
          String body = new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
          sent.add((String) ((Map<?, ?>) Json.parse(body)).get("text"));
          Scores scores = answers.get(Math.min(sent.size(), answers.size()) - 1);
          byte[] answer =
              ("{\"model\":\"original\",\"scores\":{\"toxicity\":"
                      + scores.getToxicity()
                      + ",\"severe_toxicity\":0.1,\"obscene\":0.1,\"threat\":0.1,\"insult\":"
                      + scores.getInsult()
                      + ",\"identity_attack\":0.1}}")
                  .getBytes(StandardCharsets.UTF_8);
          exchange.sendResponseHeaders(200, answer.length);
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
  void leavesATextThatFitsAloneWhateverIsInIt() {
    for (String text : Arrays.asList("", "hi", "   ", "a".repeat(Detoxify.MAX_TEXT_LENGTH))) {
      assertEquals(Arrays.asList(text), Segments.of(text, Detoxify.MAX_TEXT_LENGTH));
    }
  }

  @Test
  void cutsAfterTheLastSentenceThatFitsThenAfterTheLastWordThenAtTheLimit() {
    assertEquals(
        Arrays.asList("One two.", " Three four!", " Five six?", " Seven"),
        Segments.of("One two. Three four! Five six? Seven", 12));
    assertEquals(
        Arrays.asList("alpha beta ", "gamma delta"), Segments.of("alpha beta gamma delta", 12));
    assertEquals(Arrays.asList("abcd", "efgh", "ij"), Segments.of("abcdefghij", 4));
  }

  @Test
  void doesNotTakeAFullStopInsideAWordOrNumberForASentencesEnd() {
    assertEquals(
        Arrays.asList("v1.2.3 costs ", "4.50 today ok"),
        Segments.of("v1.2.3 costs 4.50 today ok", 16));
  }

  @Test
  void neverPartsTheTwoHalvesOfOneCharacter() {
    String face = "😀";

    assertEquals(
        Arrays.asList("a" + face, face + face, face + face),
        Segments.of("a" + face.repeat(5), 4));
  }

  @Test
  void leavesOutSegmentsThatAreOnlyWhitespaceAndSendsAnAllBlankTextWhole() {
    assertEquals(Arrays.asList("word "), Segments.of("word " + " ".repeat(10), 5));
    assertEquals(Arrays.asList(" \n\t ".repeat(4)), Segments.of(" \n\t ".repeat(4), 5));
  }

  @Test
  void losesNothingButBlankSegments() {
    String text = "The quick brown fox. Jumps over! The lazy dog? ".repeat(2_000);
    List<String> segments = Segments.of(text, Detoxify.MAX_TEXT_LENGTH);

    assertEquals(text, String.join("", segments));
    assertTrue(segments.stream().allMatch(segment -> segment.length() <= Detoxify.MAX_TEXT_LENGTH));
  }

  @Test
  void aLongTextIsSentInSegmentsAndAnalyzeReturnsEachScoresHighest() {
    assertEquals(result(0.9, 0.7), client().build().analyze(LONG));
    assertEquals(2, sent.size());
    assertEquals(LONG, String.join("", sent));
  }

  @Test
  void analyzeAsyncDoesTheSame() {
    assertEquals(result(0.9, 0.7), client().build().analyzeAsync(LONG).join());
    assertEquals(LONG, String.join("", sent));
  }

  @Test
  void analyzeSegmentsGivesOneResultPerSegmentAndAListOfOneForAShortText() {
    Detoxify detoxify = client().build();

    assertEquals(Arrays.asList(result(0.9, 0.2), result(0.3, 0.7)), detoxify.analyzeSegments(LONG));
    assertEquals(1, detoxify.analyzeSegments("short").size());
    assertEquals(1, detoxify.analyzeSegmentsAsync("short").join().size());
  }

  @Test
  void cachesEachSegmentSoARepeatSendsNothingAndTheCacheKeepsItsOwn() {
    Detoxify detoxify = client().build();
    List<AnalyzeResult> first = detoxify.analyzeSegments(LONG);

    // The list is the caller's to change; the cache's results are not in reach through it.
    first.clear();
    assertEquals(result(0.9, 0.7), detoxify.analyze(LONG));
    assertEquals(result(0.9, 0.2), detoxify.analyzeSegments(LONG).get(0));
    assertEquals(result(0.3, 0.7), detoxify.analyzeSegmentsAsync(LONG).join().get(1));
    assertEquals(2, sent.size());
  }

  @Test
  void isSentWholeWithSplitLongTextsOff() {
    answers = Arrays.asList(scores(0.1, 0.1));
    Detoxify detoxify = client().splitLongTexts(false).build();

    assertEquals(1, detoxify.analyzeSegments(LONG).size());
    assertEquals(Arrays.asList(LONG), sent);
  }
}

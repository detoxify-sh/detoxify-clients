package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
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
  private static final String LONG = "First part. ".repeat(900) + "Second part. ".repeat(600);

  private HttpServer server;
  private final List<String> sent = Collections.synchronizedList(new ArrayList<>());
  /** The scores to answer with in turn; the last repeats. */
  private volatile List<Scores> answers = Arrays.asList(scores(0.9, 0.2), scores(0.3, 0.7));

  private static Scores scores(double toxicity, double insult) {
    return new Scores(toxicity, 0.1, 0.1, 0.1, insult, 0.1);
  }

  private static AnalyzeResult result(double toxicity, double insult) {
    return new AnalyzeResult("detoxify", scores(toxicity, insult));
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
              ("{\"model\":\"detoxify\",\"scores\":{\"toxicity\":"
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
  void splitsAtTheLimitOfTheModelInForceAndAtTheDefaultsForOneItDoesNotKnow() {
    String text = "Aaaa bbbb cccc. ".repeat(200);

    assertEquals(1_500, Detoxify.maxTextLengthOf("textdetox"));
    assertEquals(2_000, Detoxify.maxTextLengthOf("unbiased"));
    assertEquals(Detoxify.MAX_TEXT_LENGTH, Detoxify.maxTextLengthOf("detoxify"));
    assertEquals(Detoxify.MAX_TEXT_LENGTH, Detoxify.maxTextLengthOf("a-later-model"));
    assertEquals(Detoxify.MAX_TEXT_LENGTH, Detoxify.maxTextLengthOf(null));

    assertEquals(3, client().model("textdetox").build().analyzeSegments(text).size());
    assertEquals(1, client().build().analyzeSegments(text).size());
    assertEquals(
        1, client().build().analyzeSegments(text, AnalyzeOptions.model("a-later-model")).size());
    assertEquals(5, sent.size());
  }

  @Test
  void theHighestIsOnlyOfTheScoresTheFirstSegmentHasAmongTheSegmentsThatHaveThem() {
    AnalyzeResult first = new AnalyzeResult("m", Scores.of(0.2, null, 0.5, 0.1, null, 0.3));
    AnalyzeResult second = new AnalyzeResult("n", Scores.of(0.6, 0.9, null, 0.4, null, 0.1));

    assertEquals(
        new AnalyzeResult("m", Scores.of(0.6, null, 0.5, 0.4, null, 0.3)),
        Detoxify.worstOf(Arrays.asList(first, second)));
  }

  @Test
  void aSeventhScoreFromAModelThatHasOneIsReadAndTheHighestAmongSegments() {
    AnalyzeResult first =
        Detoxify.readResult(
            Json.parse(
                "{\"model\":\"unbiased\",\"scores\":{\"toxicity\":0.1,\"severe_toxicity\":0.1,"
                    + "\"obscene\":0.1,\"threat\":0.1,\"insult\":0.1,\"identity_attack\":0.1,"
                    + "\"sexual_explicit\":0.2}}"));
    AnalyzeResult second =
        new AnalyzeResult("unbiased", Scores.of(0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.7));

    assertEquals(0.2, first.getScores().getSexualExplicit());
    assertEquals(second, Detoxify.worstOf(Arrays.asList(first, second)));
    // The default model's six are still a whole answer: the seventh is never required.
    assertNull(Detoxify.readResult(Json.parse(RecordingApi.OK)).getScores().getSexualExplicit());
  }

  @Test
  void isSentWholeWithSplitLongTextsOff() {
    answers = Arrays.asList(scores(0.1, 0.1));
    Detoxify detoxify = client().splitLongTexts(false).build();

    assertEquals(1, detoxify.analyzeSegments(LONG).size());
    assertEquals(Arrays.asList(LONG), sent);
  }
}

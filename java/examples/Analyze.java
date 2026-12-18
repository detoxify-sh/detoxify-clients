// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
//
//   mvn -q package -DskipTests && java -cp target/classes examples/Analyze.java
import sh.detoxify.client.AnalyzeResult;
import sh.detoxify.client.Detoxify;
import sh.detoxify.client.DetoxifyException;
import sh.detoxify.client.Scores;

public class Analyze {
  public static void main(String[] args) {
    String baseUrl = System.getenv("DETOXIFY_BASE_URL");
    String text = System.getenv("DETOXIFY_TEXT");
    Detoxify detoxify =
        Detoxify.builder()
            .baseUrl(baseUrl == null || baseUrl.isEmpty() ? Detoxify.DEFAULT_BASE_URL : baseUrl)
            .build();

    try {
      AnalyzeResult result = detoxify.analyze(text == null ? "hello" : text);
      Scores s = result.getScores();
      // Only toxicity comes from every model; the rest are null from one that has not got them.
      System.out.printf(
          "{\"ok\":true,\"model\":\"%s\",\"scores\":{\"toxicity\":%s%s%s%s%s%s%s}}%n",
          result.getModel(),
          s.getToxicity(),
          score("severe_toxicity", s.getSevereToxicity()),
          score("obscene", s.getObscene()),
          score("threat", s.getThreat()),
          score("insult", s.getInsult()),
          score("identity_attack", s.getIdentityAttack()),
          score("sexual_explicit", s.getSexualExplicit()));
    } catch (DetoxifyException e) {
      System.out.printf(
          "{\"ok\":false,\"class\":\"%s\",\"code\":%s,\"status\":%s}%n",
          e.getClass().getSimpleName(),
          e.getCode() == null ? "null" : "\"" + e.getCode() + "\"",
          e.getStatus());
    }
  }

  private static String score(String name, Double value) {
    return value == null ? "" : ",\"" + name + "\":" + value;
  }
}

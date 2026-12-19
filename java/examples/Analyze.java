// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
// With DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs
// a paid plan) and the result waited for, in place of a call that waits.
//
//   mvn -q package -DskipTests && java -cp target/classes examples/Analyze.java
import sh.detoxify.client.AnalyzeResult;
import sh.detoxify.client.AsyncResult;
import sh.detoxify.client.Detoxify;
import sh.detoxify.client.DetoxifyException;
import sh.detoxify.client.Scores;

public class Analyze {
  public static void main(String[] args) {
    String baseUrl = System.getenv("DETOXIFY_BASE_URL");
    String text = System.getenv("DETOXIFY_TEXT");
    String environment = System.getenv("DETOXIFY_EXAMPLE_ENVIRONMENT");
    Detoxify detoxify =
        Detoxify.builder()
            .baseUrl(baseUrl == null || baseUrl.isEmpty() ? Detoxify.DEFAULT_BASE_URL : baseUrl)
            .build();

    try {
      String id = null;
      AnalyzeResult result;

      if (environment != null && !environment.isEmpty()) {
        id = detoxify.submit(text == null ? "hello" : text, environment).getId();
        AsyncResult waited = detoxify.waitForResult(id);

        if (waited.getStatus() != AsyncResult.Status.COMPLETED) {
          System.out.printf(
              "{\"ok\":false,\"id\":\"%s\",\"class\":\"DetoxifyException\",\"code\":\"%s\",\"status\":null}%n",
              id, waited.getError().getCode());
          return;
        }
        result = waited.getResult();
      } else {
        result = detoxify.analyze(text == null ? "hello" : text);
      }
      Scores s = result.getScores();
      // Only toxicity comes from every model; the rest are null from one that has not got them.
      System.out.printf(
          "{\"ok\":true,%s\"model\":\"%s\",\"scores\":{\"toxicity\":%s%s%s%s%s%s%s}}%n",
          id == null ? "" : "\"id\":\"" + id + "\",",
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

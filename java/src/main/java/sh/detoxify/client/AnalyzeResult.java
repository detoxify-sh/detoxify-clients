package sh.detoxify.client;

import java.util.Objects;

/** What the API made of one piece of text: the model that scored it, and the scores. */
public final class AnalyzeResult {
  private final String model;
  private final Scores scores;

  public AnalyzeResult(String model, Scores scores) {
    this.model = model;
    this.scores = scores;
  }

  /** The model that produced the scores. */
  public String getModel() {
    return model;
  }

  public Scores getScores() {
    return scores;
  }

  @Override
  public boolean equals(Object other) {
    return other instanceof AnalyzeResult
        && model.equals(((AnalyzeResult) other).model)
        && scores.equals(((AnalyzeResult) other).scores);
  }

  @Override
  public int hashCode() {
    return Objects.hash(model, scores);
  }

  @Override
  public String toString() {
    return "AnalyzeResult{model=" + model + ", scores=" + scores + "}";
  }
}

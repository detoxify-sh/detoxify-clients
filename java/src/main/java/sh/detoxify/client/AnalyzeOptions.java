package sh.detoxify.client;

/**
 * What one call of {@link Detoxify#analyze(String, AnalyzeOptions)} or {@link
 * Detoxify#analyzeSegments(String, AnalyzeOptions)} may say for itself. Immutable.
 *
 * <pre>{@code
 * AnalyzeResult result = detoxify.analyze(text, AnalyzeOptions.model("textdetox"));
 * }</pre>
 */
public final class AnalyzeOptions {
  private static final AnalyzeOptions DEFAULTS = new AnalyzeOptions(null);

  private final String model;

  private AnalyzeOptions(String model) {
    this.model = model;
  }

  /** Nothing of the call's own: the client's settings. */
  public static AnalyzeOptions defaults() {
    return DEFAULTS;
  }

  /**
   * Scores this text with {@code model}, in place of the client's ({@link
   * Detoxify.Builder#model(String)}). Null is the client's.
   */
  public static AnalyzeOptions model(String model) {
    return model == null ? DEFAULTS : new AnalyzeOptions(model);
  }

  /** The model this call names, or null when it names none. */
  public String getModel() {
    return model;
  }

  @Override
  public String toString() {
    return "AnalyzeOptions{model=" + model + "}";
  }
}

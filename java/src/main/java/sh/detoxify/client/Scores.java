package sh.detoxify.client;

import java.util.Objects;

/**
 * Probabilities from 0 to 1 that the text is each of these. Which there are depends on the
 * model: the default model ({@code original}) has the first six, {@code unbiased} has all
 * seven, and another may have only {@link #getToxicity()}. A score the model does not return is
 * null.
 */
public final class Scores {
  private final double toxicity;
  private final Double severeToxicity;
  private final Double obscene;
  private final Double threat;
  private final Double insult;
  private final Double identityAttack;
  private final Double sexualExplicit;

  /** All six scores, as the default model returns them. */
  public Scores(
      double toxicity,
      double severeToxicity,
      double obscene,
      double threat,
      double insult,
      double identityAttack) {
    this(
        toxicity,
        Double.valueOf(severeToxicity),
        Double.valueOf(obscene),
        Double.valueOf(threat),
        Double.valueOf(insult),
        Double.valueOf(identityAttack),
        null,
        null);
  }

  // The last parameter only tells this constructor from the public one: two public ones that
  // differed by double and Double would be ambiguous to a caller holding Doubles.
  private Scores(
      double toxicity,
      Double severeToxicity,
      Double obscene,
      Double threat,
      Double insult,
      Double identityAttack,
      Double sexualExplicit,
      Void unused) {
    this.toxicity = toxicity;
    this.severeToxicity = severeToxicity;
    this.obscene = obscene;
    this.threat = threat;
    this.insult = insult;
    this.identityAttack = identityAttack;
    this.sexualExplicit = sexualExplicit;
  }

  /** The scores of a model that may not return every one: null for each it does not. */
  public static Scores of(
      double toxicity,
      Double severeToxicity,
      Double obscene,
      Double threat,
      Double insult,
      Double identityAttack) {
    return of(toxicity, severeToxicity, obscene, threat, insult, identityAttack, null);
  }

  /**
   * The scores of a model that may return a seventh, {@code sexual_explicit}: null for each it
   * does not.
   */
  public static Scores of(
      double toxicity,
      Double severeToxicity,
      Double obscene,
      Double threat,
      Double insult,
      Double identityAttack,
      Double sexualExplicit) {
    return new Scores(
        toxicity, severeToxicity, obscene, threat, insult, identityAttack, sexualExplicit, null);
  }

  /** {@code toxicity}: rude, abusive or disrespectful. Every model returns it. */
  public double getToxicity() {
    return toxicity;
  }

  /**
   * {@code severe_toxicity}: intensely hateful, aggressive or abusive. Null from a model that
   * does not return it.
   */
  public Double getSevereToxicity() {
    return severeToxicity;
  }

  /**
   * {@code obscene}: swearing, profanity or other vulgar language. Null from a model that does
   * not return it.
   */
  public Double getObscene() {
    return obscene;
  }

  /**
   * {@code threat}: a wish or intent to harm a person or group. Null from a model that does not
   * return it.
   */
  public Double getThreat() {
    return threat;
  }

  /**
   * {@code insult}: demeaning or derogatory towards a person or group. Null from a model that
   * does not return it.
   */
  public Double getInsult() {
    return insult;
  }

  /**
   * {@code identity_attack}: abuse aimed at people for who they are. Null from a model that
   * does not return it.
   */
  public Double getIdentityAttack() {
    return identityAttack;
  }

  /**
   * {@code sexual_explicit}: explicit sexual content. Null from a model that does not return
   * it.
   */
  public Double getSexualExplicit() {
    return sexualExplicit;
  }

  /** The six scores a model may leave out, in the API's order after toxicity. */
  Double[] others() {
    return new Double[] {severeToxicity, obscene, threat, insult, identityAttack, sexualExplicit};
  }

  @Override
  public boolean equals(Object other) {
    if (!(other instanceof Scores)) return false;
    Scores that = (Scores) other;
    return toxicity == that.toxicity
        && Objects.equals(severeToxicity, that.severeToxicity)
        && Objects.equals(obscene, that.obscene)
        && Objects.equals(threat, that.threat)
        && Objects.equals(insult, that.insult)
        && Objects.equals(identityAttack, that.identityAttack)
        && Objects.equals(sexualExplicit, that.sexualExplicit);
  }

  @Override
  public int hashCode() {
    return Objects.hash(
        toxicity, severeToxicity, obscene, threat, insult, identityAttack, sexualExplicit);
  }

  @Override
  public String toString() {
    StringBuilder text = new StringBuilder("Scores{toxicity=").append(toxicity);
    Double[] others = others();

    // Only the scores there are, as the API would list them.
    for (int i = 0; i < others.length; i++) {
      if (others[i] != null) {
        text.append(", ").append(Detoxify.SCORE_FIELDS[i + 1]).append('=').append(others[i]);
      }
    }
    return text.append('}').toString();
  }
}

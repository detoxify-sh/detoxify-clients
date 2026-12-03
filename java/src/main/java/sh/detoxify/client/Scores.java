package sh.detoxify.client;

import java.util.Objects;

/** Probabilities from 0 to 1 that the text is each of these. */
public final class Scores {
  private final double toxicity;
  private final double severeToxicity;
  private final double obscene;
  private final double threat;
  private final double insult;
  private final double identityAttack;

  public Scores(
      double toxicity,
      double severeToxicity,
      double obscene,
      double threat,
      double insult,
      double identityAttack) {
    this.toxicity = toxicity;
    this.severeToxicity = severeToxicity;
    this.obscene = obscene;
    this.threat = threat;
    this.insult = insult;
    this.identityAttack = identityAttack;
  }

  /** {@code toxicity}: rude, abusive or disrespectful. */
  public double getToxicity() {
    return toxicity;
  }

  /** {@code severe_toxicity}: intensely hateful, aggressive or abusive. */
  public double getSevereToxicity() {
    return severeToxicity;
  }

  /** {@code obscene}: swearing, profanity or other vulgar language. */
  public double getObscene() {
    return obscene;
  }

  /** {@code threat}: a wish or intent to harm a person or group. */
  public double getThreat() {
    return threat;
  }

  /** {@code insult}: demeaning or derogatory towards a person or group. */
  public double getInsult() {
    return insult;
  }

  /** {@code identity_attack}: abuse aimed at people for who they are. */
  public double getIdentityAttack() {
    return identityAttack;
  }

  @Override
  public boolean equals(Object other) {
    if (!(other instanceof Scores)) return false;
    Scores that = (Scores) other;
    return toxicity == that.toxicity
        && severeToxicity == that.severeToxicity
        && obscene == that.obscene
        && threat == that.threat
        && insult == that.insult
        && identityAttack == that.identityAttack;
  }

  @Override
  public int hashCode() {
    return Objects.hash(toxicity, severeToxicity, obscene, threat, insult, identityAttack);
  }

  @Override
  public String toString() {
    return "Scores{toxicity="
        + toxicity
        + ", severe_toxicity="
        + severeToxicity
        + ", obscene="
        + obscene
        + ", threat="
        + threat
        + ", insult="
        + insult
        + ", identity_attack="
        + identityAttack
        + "}";
  }
}

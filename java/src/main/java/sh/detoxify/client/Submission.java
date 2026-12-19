package sh.detoxify.client;

import java.util.Objects;

/**
 * What {@link Detoxify#submit(String, String)} answers with: where the result will be.
 * Immutable.
 */
public final class Submission {
  private final String id;
  private final String status;
  private final String environment;

  public Submission(String id, String status, String environment) {
    this.id = id;
    this.status = status;
    this.environment = environment;
  }

  /**
   * The result's id: what {@link Detoxify#getResult(String)} takes, and what a webhook's
   * delivery names ({@link WebhookEvent#getResultId()}).
   */
  public String getId() {
    return id;
  }

  /** Always {@code pending}: the text has been taken, not scored. */
  public String getStatus() {
    return status;
  }

  /** The environment the call named. */
  public String getEnvironment() {
    return environment;
  }

  @Override
  public boolean equals(Object other) {
    return other instanceof Submission
        && Objects.equals(id, ((Submission) other).id)
        && Objects.equals(status, ((Submission) other).status)
        && Objects.equals(environment, ((Submission) other).environment);
  }

  @Override
  public int hashCode() {
    return Objects.hash(id, status, environment);
  }

  @Override
  public String toString() {
    return "Submission{id=" + id + ", status=" + status + ", environment=" + environment + "}";
  }
}

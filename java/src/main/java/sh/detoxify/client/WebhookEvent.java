package sh.detoxify.client;

import java.util.Objects;

/**
 * What a webhook's delivery says happened: a result is ready, or the call could not be scored.
 * {@link Webhooks#verify(String, java.util.Map, String)} returns one. Immutable.
 */
public final class WebhookEvent {
  private final String id;
  private final String type;
  private final String created;
  private final String environment;
  private final String resultId;
  private final AnalyzeResult result;
  private final ResultError error;

  public WebhookEvent(
      String id,
      String type,
      String created,
      String environment,
      String resultId,
      AnalyzeResult result,
      ResultError error) {
    this.id = id;
    this.type = type;
    this.created = created;
    this.environment = environment;
    this.resultId = resultId;
    this.result = result;
    this.error = error;
  }

  /** This delivery's id, the same on every retry: drop one you have already handled. */
  public String getId() {
    return id;
  }

  /**
   * {@code analysis.completed} or {@code analysis.failed}; or a type newer than this client, as
   * sent.
   */
  public String getType() {
    return type;
  }

  /** When the result was ready, ISO 8601. */
  public String getCreated() {
    return created;
  }

  /** The environment the call named. */
  public String getEnvironment() {
    return environment;
  }

  /** The id the call was answered with ({@link Submission#getId()}). */
  public String getResultId() {
    return resultId;
  }

  /**
   * The scores, on {@code analysis.completed}: what {@link Detoxify#analyze(String)} would
   * have answered. Otherwise null.
   */
  public AnalyzeResult getResult() {
    return result;
  }

  /** Why, on {@code analysis.failed}; otherwise null. */
  public ResultError getError() {
    return error;
  }

  @Override
  public boolean equals(Object other) {
    if (!(other instanceof WebhookEvent)) return false;
    WebhookEvent event = (WebhookEvent) other;

    return Objects.equals(id, event.id)
        && Objects.equals(type, event.type)
        && Objects.equals(created, event.created)
        && Objects.equals(environment, event.environment)
        && Objects.equals(resultId, event.resultId)
        && Objects.equals(result, event.result)
        && Objects.equals(error, event.error);
  }

  @Override
  public int hashCode() {
    return Objects.hash(id, type, created, environment, resultId, result, error);
  }

  @Override
  public String toString() {
    return "WebhookEvent{id="
        + id
        + ", type="
        + type
        + ", created="
        + created
        + ", environment="
        + environment
        + ", resultId="
        + resultId
        + (result == null ? "" : ", result=" + result)
        + (error == null ? "" : ", error=" + error)
        + "}";
  }
}

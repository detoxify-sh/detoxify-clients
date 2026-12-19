package sh.detoxify.client;

import java.util.Objects;

/**
 * The result of an asynchronous call, as {@link Detoxify#getResult(String)} finds it: not
 * scored yet, scored, or failed. Tell them apart by {@link #getStatus()}. Immutable.
 *
 * <pre>{@code
 * AsyncResult result = detoxify.getResult(id);
 *
 * if (result.getStatus() == AsyncResult.Status.COMPLETED) {
 *   double toxicity = result.getResult().getScores().getToxicity();
 * }
 * }</pre>
 */
public final class AsyncResult {
  /** How far an asynchronous call has got. */
  public enum Status {
    /** Taken, not scored yet. */
    PENDING,
    /** Scored: {@link AsyncResult#getResult()} has the scores. */
    COMPLETED,
    /** It could not be scored: {@link AsyncResult#getError()} says why. */
    FAILED;

    /** The status as the API names it: {@code pending}, {@code completed} or {@code failed}. */
    @Override
    public String toString() {
      return this == PENDING ? "pending" : this == COMPLETED ? "completed" : "failed";
    }
  }

  private final String id;
  private final Status status;
  private final AnalyzeResult result;
  private final ResultError error;

  public AsyncResult(String id, Status status, AnalyzeResult result, ResultError error) {
    this.id = id;
    this.status = status;
    this.result = result;
    this.error = error;
  }

  /** The result's id: the one {@link Detoxify#submit(String, String)} answered with. */
  public String getId() {
    return id;
  }

  public Status getStatus() {
    return status;
  }

  /**
   * What {@link Detoxify#analyze(String)} would have answered, when {@link Status#COMPLETED};
   * otherwise null.
   */
  public AnalyzeResult getResult() {
    return result;
  }

  /** Why it could not be scored, when {@link Status#FAILED}; otherwise null. */
  public ResultError getError() {
    return error;
  }

  @Override
  public boolean equals(Object other) {
    return other instanceof AsyncResult
        && Objects.equals(id, ((AsyncResult) other).id)
        && status == ((AsyncResult) other).status
        && Objects.equals(result, ((AsyncResult) other).result)
        && Objects.equals(error, ((AsyncResult) other).error);
  }

  @Override
  public int hashCode() {
    return Objects.hash(id, status, result, error);
  }

  @Override
  public String toString() {
    return "AsyncResult{id="
        + id
        + ", status="
        + status
        + (result == null ? "" : ", result=" + result)
        + (error == null ? "" : ", error=" + error)
        + "}";
  }
}

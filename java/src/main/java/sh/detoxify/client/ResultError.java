package sh.detoxify.client;

import java.util.Map;
import java.util.Objects;

/**
 * Why an asynchronous call could not be scored: one of the API's error codes, and its meaning.
 * It is part of a result ({@link AsyncResult#getError()}) or of a webhook's delivery ({@link
 * WebhookEvent#getError()}), never thrown. Immutable.
 */
public final class ResultError {
  private final String code;
  private final String message;

  public ResultError(String code, String message) {
    this.code = code;
    this.message = message;
  }

  /** The API's stable error code: {@code analysis_timeout}, say. */
  public String getCode() {
    return code;
  }

  /** For people, and it may change: branch on the code, not on it. */
  public String getMessage() {
    return message;
  }

  /** The error an API answer or a delivery holds, or null when it holds none. */
  static ResultError read(Object json) {
    if (!(json instanceof Map)) return null;
    Object code = ((Map<?, ?>) json).get("code");
    Object message = ((Map<?, ?>) json).get("message");

    return code instanceof String && message instanceof String
        ? new ResultError((String) code, (String) message)
        : null;
  }

  @Override
  public boolean equals(Object other) {
    return other instanceof ResultError
        && Objects.equals(code, ((ResultError) other).code)
        && Objects.equals(message, ((ResultError) other).message);
  }

  @Override
  public int hashCode() {
    return Objects.hash(code, message);
  }

  @Override
  public String toString() {
    return "ResultError{code=" + code + ", message=" + message + "}";
  }
}

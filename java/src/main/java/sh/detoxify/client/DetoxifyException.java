package sh.detoxify.client;

import java.util.Collections;
import java.util.List;

/**
 * Anything the API refused, or that went wrong reaching it. Catch this to catch everything the
 * client throws; catch a subclass for one kind of problem.
 *
 * <p>{@link #getCode()} is the API's stable error code (a string, so a code newer than this
 * client still arrives); {@code "unexpected_response"} when the answer was not the API's;
 * {@code "invalid_configuration"} when the client was set up in a way it refuses (an API key in
 * client mode, say), which is found before anything is sent; {@code "invalid_webhook"} when
 * {@link Webhooks#verify(String, java.util.Map, String)} finds a delivery is not genuine; {@code
 * "wait_timeout"} when {@link Detoxify#waitForResult(String)} ran out of time; null for a
 * network problem. The message is for people and may change: branch on the code or the class,
 * not on it.
 */
public class DetoxifyException extends RuntimeException {
  private static final long serialVersionUID = 1L;

  private final String code;
  private final Integer status;
  // javac (18 and later) warns about any field declared as an interface that is not itself
  // Serializable, which List is not. The list kept here is: an unmodifiable view of the
  // caller's list, holding ErrorDetail, which is Serializable. A test serializes one.
  @SuppressWarnings("serial")
  private final List<ErrorDetail> details;
  private final String helpUrl;
  private final Integer retryAfter;

  public DetoxifyException(
      String message,
      String code,
      Integer status,
      List<ErrorDetail> details,
      String helpUrl,
      Integer retryAfter,
      Throwable cause) {
    super(message, cause);
    this.code = code;
    this.status = status;
    this.details = details == null ? null : Collections.unmodifiableList(details);
    this.helpUrl = helpUrl;
    this.retryAfter = retryAfter;
  }

  /** The API's error code, or null for a network problem. */
  public String getCode() {
    return code;
  }

  /** The HTTP status, or null if no response arrived. */
  public Integer getStatus() {
    return status;
  }

  /** Per-field problems, on {@code invalid_request}; otherwise null. */
  public List<ErrorDetail> getDetails() {
    return details;
  }

  /** Where a person can resolve it (subscribe, pay, or sign up); otherwise null. */
  public String getHelpUrl() {
    return helpUrl;
  }

  /** Seconds the API asked us to wait before trying again, or null if it did not say. */
  public Integer getRetryAfter() {
    return retryAfter;
  }
}

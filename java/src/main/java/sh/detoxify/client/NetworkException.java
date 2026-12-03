package sh.detoxify.client;

import java.util.List;

/** The API could not be reached, or did not answer in time. Retried automatically first. */
public class NetworkException extends DetoxifyException {
  private static final long serialVersionUID = 1L;

  public NetworkException(
      String message,
      String code,
      Integer status,
      List<ErrorDetail> details,
      String helpUrl,
      Integer retryAfter,
      Throwable cause) {
    super(message, code, status, details, helpUrl, retryAfter, cause);
  }
}

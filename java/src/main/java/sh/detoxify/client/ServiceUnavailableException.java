package sh.detoxify.client;

import java.util.List;

/** The service could not answer right now. Retried automatically first, except {@code internal_error}. */
public class ServiceUnavailableException extends DetoxifyException {
  private static final long serialVersionUID = 1L;

  public ServiceUnavailableException(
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

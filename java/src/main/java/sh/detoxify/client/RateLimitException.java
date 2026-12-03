package sh.detoxify.client;

import java.util.List;

/** Too many requests in a short time. Retried automatically first. */
public class RateLimitException extends DetoxifyException {
  private static final long serialVersionUID = 1L;

  public RateLimitException(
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

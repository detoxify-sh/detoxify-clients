package sh.detoxify.client;

import java.util.List;

/** The allowance is used up: the free plan's month, or the day's calls without a key. See {@link #getHelpUrl()}. */
public class QuotaExceededException extends DetoxifyException {
  private static final long serialVersionUID = 1L;

  public QuotaExceededException(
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

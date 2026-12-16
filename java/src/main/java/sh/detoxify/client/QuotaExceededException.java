package sh.detoxify.client;

import java.util.List;

/**
 * The allowance is used up: the free plan's month ({@code quota_exceeded}), the day's calls
 * without a key ({@code anonymous_quota_exceeded}), or the units a publishable key was given
 * ({@code publishable_key_exhausted}). {@link #getHelpUrl()} says where to get more, when there
 * is somewhere.
 */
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

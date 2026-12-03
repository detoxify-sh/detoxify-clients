package sh.detoxify.client;

import java.util.List;

/** The account is suspended until its unpaid usage is paid. See {@link #getHelpUrl()}. */
public class AccountSuspendedException extends DetoxifyException {
  private static final long serialVersionUID = 1L;

  public AccountSuspendedException(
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

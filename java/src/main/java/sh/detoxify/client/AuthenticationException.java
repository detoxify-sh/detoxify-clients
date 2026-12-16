package sh.detoxify.client;

import java.util.List;

/**
 * The key was not accepted ({@code unauthorized}), or a publishable key has expired ({@code
 * publishable_key_expired}): fetch a new one from your server.
 */
public class AuthenticationException extends DetoxifyException {
  private static final long serialVersionUID = 1L;

  public AuthenticationException(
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

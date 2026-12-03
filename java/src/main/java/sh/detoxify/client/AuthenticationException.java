package sh.detoxify.client;

import java.util.List;

/** The API key was not accepted ({@code unauthorized}). */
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

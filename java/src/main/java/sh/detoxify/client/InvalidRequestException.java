package sh.detoxify.client;

import java.util.List;

/** The request was not valid ({@code invalid_request}), or the text too long ({@code payload_too_large}). */
public class InvalidRequestException extends DetoxifyException {
  private static final long serialVersionUID = 1L;

  public InvalidRequestException(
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

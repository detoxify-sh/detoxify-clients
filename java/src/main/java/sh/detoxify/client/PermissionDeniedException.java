package sh.detoxify.client;

import java.util.List;

/**
 * The key is genuine and may not be used this way ({@code key_not_allowed}): a publishable key
 * from an origin or device it is not locked to, or used for anything but analyzing. Or the
 * account's plan does not have what was asked for: a model ({@code model_not_allowed}), or an
 * asynchronous call ({@code plan_required}). {@link #getHelpUrl()} says where to get it.
 */
public class PermissionDeniedException extends DetoxifyException {
  private static final long serialVersionUID = 1L;

  public PermissionDeniedException(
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

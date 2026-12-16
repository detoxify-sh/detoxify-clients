package sh.detoxify.client;

import java.io.Serializable;
import java.util.Objects;

/** One problem with one field of a request, on {@code invalid_request}. */
public final class ErrorDetail implements Serializable {
  private static final long serialVersionUID = 1L;

  private final String path;
  private final String message;

  public ErrorDetail(String path, String message) {
    this.path = path;
    this.message = message;
  }

  public String getPath() {
    return path;
  }

  public String getMessage() {
    return message;
  }

  @Override
  public boolean equals(Object other) {
    return other instanceof ErrorDetail
        && path.equals(((ErrorDetail) other).path)
        && message.equals(((ErrorDetail) other).message);
  }

  @Override
  public int hashCode() {
    return Objects.hash(path, message);
  }

  @Override
  public String toString() {
    return "ErrorDetail{path=" + path + ", message=" + message + "}";
  }
}

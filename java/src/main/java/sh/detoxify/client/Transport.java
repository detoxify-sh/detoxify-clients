package sh.detoxify.client;

import java.net.URI;
import java.time.Duration;
import java.util.Map;
import java.util.concurrent.CompletableFuture;

/**
 * How a request reaches the API. There are two: {@link JdkTransport} on a Java runtime with
 * {@code java.net.http}, and {@link UrlConnectionTransport} where there is none, which is
 * Android. Nothing outside those two classes may name a type the other platform lacks, so that
 * one jar loads on both.
 */
interface Transport {
  /**
   * Sends one request: a POST, or a GET, which has no body ({@code body} is then null). The
   * future fails only when no response arrived; any response, whatever its status, completes
   * it.
   */
  CompletableFuture<Response> send(
      String method, URI url, Map<String, String> headers, String body, Duration timeout);

  /** Whether a failure of {@link #send} means the API did not answer in time. */
  boolean timedOut(Throwable failure);

  /** What came back: all the client reads of a response. */
  final class Response {
    final int status;
    /** The Retry-After header as sent, or null. */
    final String retryAfter;
    final String body;

    Response(int status, String retryAfter, String body) {
      this.status = status;
      this.retryAfter = retryAfter;
      this.body = body;
    }
  }

  /** The transport for the runtime this is: {@code java.net.http} where it exists. */
  static Transport forThisRuntime() {
    try {
      Class.forName("java.net.http.HttpClient");
    } catch (ClassNotFoundException | LinkageError e) {
      return new UrlConnectionTransport();
    }
    return new JdkTransport(null);
  }
}

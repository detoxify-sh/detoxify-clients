package sh.detoxify.client;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.SocketTimeoutException;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.SynchronousQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Requests through {@link HttpURLConnection}, for Android, which has no {@code java.net.http}.
 * It blocks, so each request takes a thread of this class's own pool until it is answered:
 * never the caller's (on Android that may be the main thread, where the network is forbidden),
 * and never the common pool's, which is small and shared.
 */
final class UrlConnectionTransport implements Transport {
  private static final AtomicInteger THREADS = new AtomicInteger();

  /** Threads are made as needed, are daemons, and go away after a minute without work. */
  private static final ExecutorService POOL =
      new ThreadPoolExecutor(
          0,
          Integer.MAX_VALUE,
          60,
          TimeUnit.SECONDS,
          new SynchronousQueue<>(),
          work -> {
            Thread thread = new Thread(work, "detoxify-http-" + THREADS.incrementAndGet());

            thread.setDaemon(true);
            return thread;
          });

  @Override
  public CompletableFuture<Response> send(
      String method, URI url, Map<String, String> headers, String body, Duration timeout) {
    CompletableFuture<Response> result = new CompletableFuture<>();

    POOL.execute(
        () -> {
          try {
            result.complete(exchange(method, url, headers, body, timeout));
          } catch (Throwable failure) {
            result.completeExceptionally(failure);
          }
        });
    return result;
  }

  private static Response exchange(
      String method, URI url, Map<String, String> headers, String body, Duration timeout)
      throws IOException {
    long deadline = System.nanoTime() + timeout.toNanos();
    HttpURLConnection connection = (HttpURLConnection) url.toURL().openConnection();

    try {
      connection.setRequestMethod(method);
      connection.setInstanceFollowRedirects(false);
      connection.setUseCaches(false);
      // Only for a request with a body: asked to write one, HttpURLConnection turns a GET into
      // a POST.
      connection.setDoOutput(body != null);
      connection.setConnectTimeout(millisLeft(deadline));
      // Until the connection is made; set again below to what is then left of the attempt.
      connection.setReadTimeout(millisLeft(deadline));
      headers.forEach(connection::setRequestProperty);
      // Buffered, not streamed: in streaming mode HttpURLConnection cannot read a 401's body.
      if (body != null) {
        try (OutputStream out = connection.getOutputStream()) {
          out.write(body.getBytes(StandardCharsets.UTF_8));
        }
      }
      connection.setReadTimeout(millisLeft(deadline));
      int status = connection.getResponseCode();
      String retryAfter = connection.getHeaderField("retry-after");
      // An error's body is on a stream of its own, and there is none when it had no body.
      InputStream in = status >= 400 ? connection.getErrorStream() : connection.getInputStream();

      return new Response(status, retryAfter, in == null ? "" : read(in, connection, deadline));
    } finally {
      connection.disconnect();
    }
  }

  private static String read(InputStream in, HttpURLConnection connection, long deadline)
      throws IOException {
    ByteArrayOutputStream body = new ByteArrayOutputStream();
    byte[] buffer = new byte[8192];

    try (InputStream closing = in) {
      for (int count; (count = closing.read(buffer)) != -1; ) {
        body.write(buffer, 0, count);
        // A read timeout is for each read: without this a body that trickles in could take
        // any length of time.
        if (System.nanoTime() - deadline >= 0) {
          throw new SocketTimeoutException("The response took too long.");
        }
      }
    }
    return new String(body.toByteArray(), StandardCharsets.UTF_8);
  }

  /** What is left of the attempt, at least a millisecond: 0 would mean no timeout at all. */
  private static int millisLeft(long deadline) throws SocketTimeoutException {
    long left = (deadline - System.nanoTime()) / 1_000_000;

    if (left <= 0) throw new SocketTimeoutException("The request took too long.");
    return (int) Math.min(left, Integer.MAX_VALUE);
  }

  @Override
  public boolean timedOut(Throwable failure) {
    return failure instanceof SocketTimeoutException;
  }
}

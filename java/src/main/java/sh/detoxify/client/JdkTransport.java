package sh.detoxify.client;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.HttpTimeoutException;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Map;
import java.util.concurrent.CompletableFuture;

/** Requests through {@code java.net.http}, which every Java runtime since 11 has but Android. */
final class JdkTransport implements Transport {
  private final HttpClient http;

  /** @param http an {@link HttpClient} of the caller's own, or null for a new one */
  JdkTransport(Object http) {
    this.http = http != null ? (HttpClient) http : HttpClient.newHttpClient();
  }

  @Override
  public CompletableFuture<Response> send(
      String method, URI url, Map<String, String> headers, String body, Duration timeout) {
    HttpRequest.Builder request =
        HttpRequest.newBuilder(url)
            .timeout(timeout)
            .method(
                method,
                body == null
                    ? HttpRequest.BodyPublishers.noBody()
                    : HttpRequest.BodyPublishers.ofString(body, StandardCharsets.UTF_8));

    headers.forEach(request::header);
    return http.sendAsync(request.build(), HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
        .thenApply(
            response ->
                new Response(
                    response.statusCode(),
                    response.headers().firstValue("retry-after").orElse(null),
                    response.body()));
  }

  @Override
  public boolean timedOut(Throwable failure) {
    return failure instanceof HttpTimeoutException;
  }
}

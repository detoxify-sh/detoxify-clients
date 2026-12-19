package sh.detoxify.client;

import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.Map;

/**
 * A stand-in for the API that records the texts it is sent, and the model named with each, for
 * the cache stores' tests.
 */
final class RecordingApi implements AutoCloseable {
  static final String OK =
      "{\"model\":\"detoxify\",\"scores\":{\"toxicity\":0.9,\"severe_toxicity\":0.1,"
          + "\"obscene\":0.8,\"threat\":0.01,\"insult\":0.7,\"identity_attack\":0.02}}";
  /** What the model textdetox answers: its one score. */
  static final String ONE_SCORE = "{\"model\":\"textdetox\",\"scores\":{\"toxicity\":0.9}}";

  private static final String INVALID =
      "{\"error\":{\"code\":\"invalid_request\",\"message\":\"No.\"}}";

  final List<String> texts = Collections.synchronizedList(new ArrayList<>());
  /** Each request's model, null where it named none. */
  final List<String> models = Collections.synchronizedList(new ArrayList<>());
  /** The statuses to answer with in turn; the last repeats. */
  volatile List<Integer> statuses = Arrays.asList(200);

  private final HttpServer server;

  RecordingApi() throws IOException {
    server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
    server.createContext(
        "/v1/analyze",
        exchange -> {
          String body = new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
          Map<?, ?> sent = (Map<?, ?>) Json.parse(body);
          String model = (String) sent.get("model");
          int status;

          synchronized (texts) {
            texts.add((String) sent.get("text"));
            models.add(model);
            status = statuses.get(Math.min(texts.size(), statuses.size()) - 1);
          }
          String ok = "textdetox".equals(model) ? ONE_SCORE : OK;
          byte[] answer = (status == 200 ? ok : INVALID).getBytes(StandardCharsets.UTF_8);

          exchange.sendResponseHeaders(status, answer.length);
          try (OutputStream out = exchange.getResponseBody()) {
            out.write(answer);
          }
        });
    server.start();
  }

  String url() {
    return "http://127.0.0.1:" + server.getAddress().getPort();
  }

  /** A client of this server with no key and no retries. */
  Detoxify.Builder client() {
    return Detoxify.builder().apiKey(null).maxRetries(0).baseUrl(url());
  }

  @Override
  public void close() {
    server.stop(0);
  }

  /** conformance/cache.json: what every client's cache store must do. */
  static Map<?, ?> spec() throws IOException {
    return (Map<?, ?>)
        Json.parse(
            new String(
                Files.readAllBytes(Paths.get("..", "conformance", "cache.json")),
                StandardCharsets.UTF_8));
  }
}

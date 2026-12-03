package sh.detoxify.client;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.HttpTimeoutException;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.ZonedDateTime;
import java.time.format.DateTimeFormatter;
import java.time.format.DateTimeParseException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.TimeUnit;
import java.util.function.Function;

/**
 * The Detoxify API.
 *
 * <pre>{@code
 * Detoxify detoxify = Detoxify.create(); // reads DETOXIFY_API_KEY
 * AnalyzeResult result = detoxify.analyze("You are a wonderful person");
 * double toxicity = result.getScores().getToxicity();
 * }</pre>
 *
 * <p>Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
 * network failures) are retried, waiting as the API asks or backing off. A call the API served
 * but whose answer was lost on the way back is charged again when retried.
 *
 * <p>Results are kept in memory, so analyzing the same text again neither calls the API nor is
 * charged: by default 1000 of them, each for six hours (see {@link Builder#cache(CacheOptions)}). Errors are
 * never kept.
 *
 * <p>A client is safe to share between threads; make one and reuse it.
 */
public final class Detoxify {
  /** This library's version, sent in its User-Agent: the one in the repository's VERSION. */
  public static final String VERSION = "0.1.0";

  public static final String DEFAULT_BASE_URL = "https://api.detoxify.sh";

  /** Codes that may succeed if the same call is made again. */
  private static final Set<String> RETRIED_CODES =
      new HashSet<>(
          Arrays.asList(
              "rate_limited",
              "overloaded",
              "auth_unavailable",
              "metering_unavailable",
              "analysis_failed",
              "analysis_timeout"));

  private static final String[] SCORE_FIELDS = {
    "toxicity", "severe_toxicity", "obscene", "threat", "insult", "identity_attack"
  };

  /** The longest wait a Retry-After can ask for; a longer one is waited this long. */
  private static final int MAX_RETRY_AFTER_SECONDS = 60;

  /** Waits before a retry. Replaced in tests so that no real time passes. */
  interface Waiter {
    CompletableFuture<Void> after(Duration delay);
  }

  private static final Waiter REAL_TIME =
      delay ->
          CompletableFuture.runAsync(
              () -> {},
              CompletableFuture.delayedExecutor(delay.toMillis(), TimeUnit.MILLISECONDS));

  private final String apiKey;
  private final String baseUrl;
  private final Duration timeout;
  private final int maxRetries;
  private final HttpClient http;
  private final Waiter waiter;
  /** Null when the client keeps no results. */
  private final LruCache<String, AnalyzeResult> cache;

  private Detoxify(Builder builder) {
    String key = builder.apiKeySet ? builder.apiKey : builder.environment.apply("DETOXIFY_API_KEY");

    this.apiKey = key == null || key.isEmpty() ? null : key;
    this.baseUrl = builder.baseUrl.replaceAll("/+$", "");
    this.timeout = builder.timeout;
    this.maxRetries = builder.maxRetries;
    this.http = builder.httpClient != null ? builder.httpClient : HttpClient.newHttpClient();
    this.waiter = builder.waiter;
    this.cache = builder.cache.getMaxSize() == 0 ? null : new LruCache<>(builder.cache);
  }

  /** A client with every default: the key from {@code DETOXIFY_API_KEY}, the production API. */
  public static Detoxify create() {
    return builder().build();
  }

  public static Builder builder() {
    return new Builder();
  }

  public String getBaseUrl() {
    return baseUrl;
  }

  @Override
  public String toString() {
    return "Detoxify{baseUrl=" + baseUrl + "}";
  }

  /**
   * Scores one piece of text.
   *
   * @throws DetoxifyException or one of its subclasses
   */
  public AnalyzeResult analyze(String text) {
    try {
      return analyzeAsync(text).join();
    } catch (CompletionException e) {
      if (e.getCause() instanceof RuntimeException) throw (RuntimeException) e.getCause();
      throw e;
    }
  }

  /**
   * Scores one piece of text, without blocking. The future fails with a {@link
   * DetoxifyException} (or one of its subclasses).
   */
  public CompletableFuture<AnalyzeResult> analyzeAsync(String text) {
    if (text == null) throw new NullPointerException("analyze() takes the text to analyze.");
    if (cache != null) {
      AnalyzeResult cached = cache.get(text);
      if (cached != null) return CompletableFuture.completedFuture(cached);
    }
    HttpRequest.Builder request =
        HttpRequest.newBuilder(URI.create(baseUrl + "/v1/analyze"))
            .timeout(timeout)
            .header("accept", "application/json")
            .header("content-type", "application/json")
            .header(
                "user-agent",
                "detoxify-sh-java/" + VERSION + " (java/" + System.getProperty("java.version") + ")")
            .POST(
                HttpRequest.BodyPublishers.ofString(
                    "{\"text\":" + Json.quote(text) + "}", StandardCharsets.UTF_8));

    if (apiKey != null) request.header("authorization", "Bearer " + apiKey);
    CompletableFuture<AnalyzeResult> result = attempt(request.build(), 0);
    if (cache == null) return result;
    return result.thenApply(
        analyzed -> {
          cache.put(text, analyzed);
          return analyzed;
        });
  }

  private CompletableFuture<AnalyzeResult> attempt(HttpRequest request, int retry) {
    return http.sendAsync(request, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
        .handle(
            (response, failure) ->
                failure == null ? interpret(response) : Outcome.failed(networkError(failure), true))
        .thenCompose(
            outcome -> {
              if (outcome.result != null) return CompletableFuture.completedFuture(outcome.result);
              if (!outcome.retry || retry >= maxRetries) {
                return CompletableFuture.<AnalyzeResult>failedFuture(outcome.error);
              }
              return waiter
                  .after(delay(outcome.error, retry))
                  .thenCompose(ignored -> attempt(request, retry + 1));
            });
  }

  private Duration delay(DetoxifyException error, int retry) {
    if (error.getRetryAfter() != null) {
      return Duration.ofSeconds(Math.min(error.getRetryAfter(), MAX_RETRY_AFTER_SECONDS));
    }
    double seconds = 0.5 * Math.pow(2, retry) * (0.5 + ThreadLocalRandom.current().nextDouble());
    return Duration.ofNanos((long) (seconds * 1e9));
  }

  private NetworkException networkError(Throwable failure) {
    Throwable cause = failure instanceof CompletionException ? failure.getCause() : failure;
    boolean timedOut = cause instanceof HttpTimeoutException;

    return new NetworkException(
        timedOut
            ? "The API did not answer within " + timeout.toMillis() + " ms."
            : "The API could not be reached.",
        null,
        null,
        null,
        null,
        null,
        cause instanceof IOException || timedOut ? cause : failure);
  }

  /** What one response means: the result, or the error and whether to retry it. */
  private static Outcome interpret(HttpResponse<String> response) {
    int status = response.statusCode();
    Integer retryAfter = parseRetryAfter(response.headers().firstValue("retry-after").orElse(null));
    Object json;

    try {
      json = Json.parse(response.body());
    } catch (IllegalArgumentException e) {
      json = null;
    }

    if (status == 200) {
      AnalyzeResult result = readResult(json);
      return result != null ? Outcome.of(result) : Outcome.failed(unexpected(status, retryAfter), false);
    }

    Object error = json instanceof Map ? ((Map<?, ?>) json).get("error") : null;
    if (!(error instanceof Map)
        || !(((Map<?, ?>) error).get("code") instanceof String)
        || !(((Map<?, ?>) error).get("message") instanceof String)) {
      return Outcome.failed(unexpected(status, retryAfter), status >= 502 && status <= 504);
    }
    Map<?, ?> fields = (Map<?, ?>) error;
    String code = (String) fields.get("code");
    String message = (String) fields.get("message");
    Object helpUrl = fields.get("help_url");

    return Outcome.failed(
        errorFor(
            message,
            code,
            status,
            readDetails(fields.get("details")),
            helpUrl instanceof String ? (String) helpUrl : null,
            retryAfter),
        RETRIED_CODES.contains(code));
  }

  private static DetoxifyException errorFor(
      String message,
      String code,
      int status,
      List<ErrorDetail> details,
      String helpUrl,
      Integer retryAfter) {
    switch (code) {
      case "invalid_request":
      case "payload_too_large":
        return new InvalidRequestException(message, code, status, details, helpUrl, retryAfter, null);
      case "unauthorized":
        return new AuthenticationException(message, code, status, details, helpUrl, retryAfter, null);
      case "quota_exceeded":
      case "anonymous_quota_exceeded":
        return new QuotaExceededException(message, code, status, details, helpUrl, retryAfter, null);
      case "account_suspended":
        return new AccountSuspendedException(
            message, code, status, details, helpUrl, retryAfter, null);
      case "rate_limited":
        return new RateLimitException(message, code, status, details, helpUrl, retryAfter, null);
      case "internal_error":
      case "analysis_failed":
      case "overloaded":
      case "auth_unavailable":
      case "metering_unavailable":
      case "analysis_timeout":
        return new ServiceUnavailableException(
            message, code, status, details, helpUrl, retryAfter, null);
      default:
        return new DetoxifyException(message, code, status, details, helpUrl, retryAfter, null);
    }
  }

  private static List<ErrorDetail> readDetails(Object details) {
    if (!(details instanceof List)) return null;
    List<ErrorDetail> result = new ArrayList<>();

    for (Object detail : (List<?>) details) {
      if (detail instanceof Map) {
        Map<?, ?> fields = (Map<?, ?>) detail;
        result.add(
            new ErrorDetail(String.valueOf(fields.get("path")), String.valueOf(fields.get("message"))));
      }
    }
    return result;
  }

  private static AnalyzeResult readResult(Object json) {
    if (!(json instanceof Map)) return null;
    Map<?, ?> fields = (Map<?, ?>) json;
    Object model = fields.get("model");
    Object scores = fields.get("scores");

    if (!(model instanceof String) || !(scores instanceof Map)) return null;
    double[] values = new double[SCORE_FIELDS.length];

    for (int i = 0; i < SCORE_FIELDS.length; i++) {
      Object value = ((Map<?, ?>) scores).get(SCORE_FIELDS[i]);

      if (!(value instanceof Double)) return null;
      values[i] = (Double) value;
    }
    return new AnalyzeResult(
        (String) model,
        new Scores(values[0], values[1], values[2], values[3], values[4], values[5]));
  }

  private static DetoxifyException unexpected(int status, Integer retryAfter) {
    return new DetoxifyException(
        "The API answered with an unexpected response (HTTP " + status + ").",
        "unexpected_response",
        status,
        null,
        null,
        retryAfter,
        null);
  }

  /** Retry-After in seconds, from either form it may take (seconds, or an HTTP date). */
  static Integer parseRetryAfter(String value) {
    if (value == null || value.trim().isEmpty()) return null;
    String trimmed = value.trim();

    if (trimmed.matches("\\d+")) {
      try {
        return Integer.valueOf(trimmed);
      } catch (NumberFormatException e) {
        return Integer.MAX_VALUE;
      }
    }
    try {
      ZonedDateTime at = ZonedDateTime.parse(trimmed, DateTimeFormatter.RFC_1123_DATE_TIME);
      long millis = Duration.between(ZonedDateTime.now(at.getZone()), at).toMillis();

      return (int) Math.max(0, (millis + 999) / 1000);
    } catch (DateTimeParseException e) {
      return null;
    }
  }

  private static final class Outcome {
    final AnalyzeResult result;
    final DetoxifyException error;
    final boolean retry;

    private Outcome(AnalyzeResult result, DetoxifyException error, boolean retry) {
      this.result = result;
      this.error = error;
      this.retry = retry;
    }

    static Outcome of(AnalyzeResult result) {
      return new Outcome(result, null, false);
    }

    static Outcome failed(DetoxifyException error, boolean retry) {
      return new Outcome(null, error, retry);
    }
  }

  /** Settings for a {@link Detoxify} client. */
  public static final class Builder {
    private String apiKey;
    private boolean apiKeySet;
    private String baseUrl = DEFAULT_BASE_URL;
    private Duration timeout = Duration.ofSeconds(30);
    private int maxRetries = 2;
    private HttpClient httpClient;
    private Function<String, String> environment = System::getenv;
    private Waiter waiter = REAL_TIME;
    private CacheOptions cache = CacheOptions.defaults();

    private Builder() {}

    /**
     * Your API key ({@code dtx_…}). Defaults to the {@code DETOXIFY_API_KEY} environment
     * variable; null calls without a key, with the small anonymous allowance.
     */
    public Builder apiKey(String apiKey) {
      this.apiKey = apiKey;
      this.apiKeySet = true;
      return this;
    }

    /** Defaults to {@value Detoxify#DEFAULT_BASE_URL}. */
    public Builder baseUrl(String baseUrl) {
      this.baseUrl = baseUrl;
      return this;
    }

    /** How long one attempt may take. Default 30 seconds. */
    public Builder timeout(Duration timeout) {
      this.timeout = timeout;
      return this;
    }

    /** How many times to retry a call that may succeed if retried. Default 2. */
    public Builder maxRetries(int maxRetries) {
      this.maxRetries = maxRetries;
      return this;
    }

    /** An {@link HttpClient} of your own, for a proxy or other settings. */
    public Builder httpClient(HttpClient httpClient) {
      this.httpClient = httpClient;
      return this;
    }

    /**
     * How many results to keep in memory, and for how long. Default {@link
     * CacheOptions#defaults()}: 1000 results, each kept six hours. {@link
     * CacheOptions#disabled()} (or null) keeps none.
     */
    public Builder cache(CacheOptions cache) {
      this.cache = cache == null ? CacheOptions.disabled() : cache;
      return this;
    }

    Builder environment(Function<String, String> environment) {
      this.environment = environment;
      return this;
    }

    Builder waiter(Waiter waiter) {
      this.waiter = waiter;
      return this;
    }

    public Detoxify build() {
      return new Detoxify(this);
    }
  }
}

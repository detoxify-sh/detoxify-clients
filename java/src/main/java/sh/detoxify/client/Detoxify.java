package sh.detoxify.client;

import java.io.IOException;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.time.Duration;
import java.time.ZonedDateTime;
import java.time.format.DateTimeFormatter;
import java.time.format.DateTimeParseException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.TimeUnit;
import java.util.function.BiConsumer;
import java.util.function.Function;
import java.util.function.Supplier;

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
 * never kept. To share results between processes, keep them in Redis or a database instead
 * (see {@link Builder#cacheStore(CacheStore)}).
 *
 * <p>A text longer than the model takes ({@link #MAX_TEXT_LENGTHS}) is sent as several requests
 * (see {@link Builder#splitLongTexts(boolean)} and {@link #analyzeSegments(String)}).
 *
 * <p>The API has more than one model: {@link Builder#model(String)} names one for every call,
 * and {@link AnalyzeOptions#model(String)} for one call.
 *
 * <p>In an app on someone else's device, never use your API key. Your server mints a
 * short-lived publishable key ({@link #createPublishableKey(PublishableKeyOptions)}) locked to
 * the device, and the app uses that:
 *
 * <pre>{@code
 * Detoxify detoxify = Detoxify.builder()
 *     .publishableKey(device -> myServer.fetchDetoxifyKey(device.thumbprint()))
 *     .build();
 * }</pre>
 *
 * <p>Given a publishable key, or on Android, a client is in {@link Mode#CLIENT} without being
 * told: it never reads {@code DETOXIFY_API_KEY} and refuses an API key.
 *
 * <p>A client is safe to share between threads; make one and reuse it.
 */
public final class Detoxify {
  /** This library's version, sent in its User-Agent: the one in the repository's VERSION. */
  public static final String VERSION = "2.0.0";

  public static final String DEFAULT_BASE_URL = "https://api.detoxify.sh";

  /**
   * The longest text the API takes in one request, in UTF-16 code units ({@link
   * String#length()}), when no model is named.
   */
  public static final int MAX_TEXT_LENGTH = 12_000;

  /** The longest text each model takes. A model that costs more to run takes less at once. */
  public static final Map<String, Integer> MAX_TEXT_LENGTHS = maxTextLengths();

  private static Map<String, Integer> maxTextLengths() {
    Map<String, Integer> lengths = new TreeMap<>();

    lengths.put("original", MAX_TEXT_LENGTH);
    lengths.put("unbiased", 2_000);
    lengths.put("multilingual", 12_000);
    lengths.put("textdetox", 1_500);
    lengths.put("granite", 12_000);
    return Collections.unmodifiableMap(lengths);
  }

  /** Where a text for this model is split: its own limit, or the default's for one unknown here. */
  static int maxTextLengthOf(String model) {
    Integer length = model == null ? null : MAX_TEXT_LENGTHS.get(model);

    return length == null ? MAX_TEXT_LENGTH : length;
  }

  /** The model whose answer always has its six scores. */
  private static final String ORIGINAL_MODEL = "original";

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

  static final String[] SCORE_FIELDS = {
    "toxicity",
    "severe_toxicity",
    "obscene",
    "threat",
    "insult",
    "identity_attack",
    "sexual_explicit"
  };

  /**
   * How many of SCORE_FIELDS, from the first, the default model always answers with; {@code
   * sexual_explicit} is another model's.
   */
  private static final int ORIGINAL_SCORE_FIELDS = 6;

  /** The runtime, for the User-Agent. Android's java.version says nothing ("0"). */
  private static final String RUNTIME =
      onAndroid(System::getProperty)
          ? "android; art/" + System.getProperty("java.vm.version")
          : "java/" + System.getProperty("java.version");

  private static final String API_KEY_PREFIX = "dtx_";
  private static final String PUBLISHABLE_KEY_PREFIX = "dtxp_";

  /** The longest wait a Retry-After can ask for; a longer one is waited this long. */
  private static final int MAX_RETRY_AFTER_SECONDS = 60;

  /** Waits before a retry. Replaced in tests so that no real time passes. */
  interface Waiter {
    CompletableFuture<Void> after(Duration delay);
  }

  /** Made when a call first has to wait: most clients never retry. */
  static final class Timer {
    static final ScheduledExecutorService INSTANCE = daemonTimer();
  }

  private static ScheduledExecutorService daemonTimer() {
    ScheduledThreadPoolExecutor timer =
        new ScheduledThreadPoolExecutor(
            1,
            work -> {
              Thread thread = new Thread(work, "detoxify-retry");

              thread.setDaemon(true);
              return thread;
            });

    // Its one thread goes away when there is nothing to wait for.
    timer.setKeepAliveTime(10, TimeUnit.SECONDS);
    timer.allowCoreThreadTimeOut(true);
    return timer;
  }

  // Not CompletableFuture.delayedExecutor, nor failedFuture below: Android before 12 has
  // neither.
  private static final Waiter REAL_TIME =
      delay -> {
        CompletableFuture<Void> done = new CompletableFuture<>();

        Timer.INSTANCE.schedule(() -> done.complete(null), delay.toNanos(), TimeUnit.NANOSECONDS);
        return done;
      };

  private static <T> CompletableFuture<T> failed(Throwable failure) {
    CompletableFuture<T> future = new CompletableFuture<>();

    future.completeExceptionally(failure);
    return future;
  }

  /**
   * Whether this is Android, the one place client mode is chosen without being asked for: an
   * app there is on someone else's device.
   */
  static boolean onAndroid(Function<String, String> property) {
    return "Android Runtime".equals(property.apply("java.runtime.name"))
        || "The Android Project".equals(property.apply("java.vm.vendor"));
  }

  private final Mode mode;
  private final String apiKey;
  /** Client mode: how to get a publishable key, or null when there is one key or none. */
  private final Supplier<String> provider;
  /** Client mode: the device key each request is signed with, or null. */
  private final DeviceKey deviceKey;
  /** Guards the two fields below. Never held while the provider runs. */
  private final Object keyLock = new Object();
  /** Client mode: the publishable key in use, or null. */
  private String publishableKey;
  /** The fetch of a publishable key that is under way, which calls made meanwhile share. */
  private CompletableFuture<String> fetchingKey;
  /** The model calls are scored with unless they name one, or null for the API's default. */
  private final String model;
  private final String baseUrl;
  private final Duration timeout;
  private final int maxRetries;
  private final Transport transport;
  private final Waiter waiter;
  private final boolean splitLongTexts;
  /** Null when the client keeps no results. */
  private final LruCache<String, AnalyzeResult> cache;
  /** Where results are kept in place of memory, or null. */
  private final StoreCache store;

  private Detoxify(Builder builder) {
    if (builder.modeSet && builder.mode == null) {
      throw configurationError("mode must be Mode.SERVER or Mode.CLIENT.");
    }
    boolean forDevice =
        builder.publishableKey != null
            || builder.publishableKeyProvider != null
            || builder.deviceKeyProvider != null
            || builder.deviceKey != null;

    // Not asked for, it is client mode where nothing else makes sense: with a publishable key,
    // which only client mode takes, and on Android, where an API key could be read out of the
    // app.
    this.mode =
        builder.modeSet
            ? builder.mode
            : forDevice || onAndroid(builder.property) ? Mode.CLIENT : Mode.SERVER;

    if (mode == Mode.CLIENT) {
      // The environment is not read at all: a variable meant for a server must not end up as
      // the credential of an app.
      if (builder.apiKey != null && !builder.apiKey.isEmpty()) {
        throw configurationError(
            "An API key must not be used in client mode: anyone with the app could read it. Mint a"
                + " publishable key on your server (createPublishableKey) and pass it as"
                + " publishableKey.");
      }
      this.apiKey = null;
      this.publishableKey =
          builder.publishableKey == null ? null : checkedPublishableKey(builder.publishableKey);
      if (builder.deviceKeyProvider != null) {
        // A function that takes the device key is asking for the device lock: without a key
        // of the app's own, one is made here, in memory.
        DeviceKey device = builder.deviceKey != null ? builder.deviceKey : DeviceKey.generate();
        Function<DeviceKey, String> fetch = builder.deviceKeyProvider;

        this.deviceKey = device;
        this.provider = () -> fetch.apply(device);
      } else {
        this.deviceKey = builder.deviceKey;
        this.provider = builder.publishableKeyProvider;
      }
    } else {
      String key =
          builder.apiKeySet ? builder.apiKey : builder.environment.apply("DETOXIFY_API_KEY");

      this.apiKey = key == null || key.isEmpty() ? null : key;
      if (apiKey != null && apiKey.startsWith(PUBLISHABLE_KEY_PREFIX)) {
        throw configurationError(
            "A publishable key is for client mode: pass it as publishableKey with"
                + " mode(Mode.CLIENT).");
      }
      if (forDevice) {
        throw configurationError(
            "publishableKey and deviceKey are for client mode: set mode(Mode.CLIENT).");
      }
      this.provider = null;
      this.publishableKey = null;
      this.deviceKey = null;
    }
    this.model = checkedModel(builder.model);
    this.baseUrl = builder.baseUrl.replaceAll("/+$", "");
    this.timeout = builder.timeout;
    this.maxRetries = builder.maxRetries;
    this.transport =
        builder.transport != null
            ? builder.transport
            : builder.httpClient != null
                ? new JdkTransport(builder.httpClient)
                : Transport.forThisRuntime();
    this.waiter = builder.waiter;
    this.splitLongTexts = builder.splitLongTexts;
    this.store =
        builder.cacheStore == null
            ? null
            : new StoreCache(builder.cacheStore, builder.cacheTimeout, builder.onCacheError);
    this.cache =
        store != null || builder.cache.getMaxSize() == 0 ? null : new LruCache<>(builder.cache);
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

  /** Whether this client holds an API key ({@link Mode#SERVER}) or a publishable key. */
  public Mode getMode() {
    return mode;
  }

  /** The model calls are scored with unless they name one; null for the API's default. */
  public String getModel() {
    return model;
  }

  @Override
  public String toString() {
    return "Detoxify{baseUrl=" + baseUrl + "}";
  }

  /**
   * Server mode. Mints a publishable key with the API's defaults: see {@link
   * #createPublishableKey(PublishableKeyOptions)}.
   *
   * @throws DetoxifyException or one of its subclasses
   */
  public PublishableKey createPublishableKey() {
    return createPublishableKey(PublishableKeyOptions.defaults());
  }

  /**
   * Server mode. Mints a publishable key for an app to call the API with, so your API key
   * never leaves your server. Send its {@link PublishableKey#getKey()} to the app. Its calls
   * count against your account exactly as your own do. Minting is free.
   *
   * <p>Retried like {@link #analyze(String)}, and never answered from the cache.
   *
   * @throws DetoxifyException or one of its subclasses; with the code {@code
   *     invalid_configuration}, before anything is sent, from a client in client mode or one
   *     with no API key
   */
  public PublishableKey createPublishableKey(PublishableKeyOptions options) {
    return await(createPublishableKeyAsync(options));
  }

  /**
   * Mints a publishable key, without blocking, as {@link
   * #createPublishableKey(PublishableKeyOptions)} does. The future fails with a {@link
   * DetoxifyException} (or one of its subclasses).
   */
  public CompletableFuture<PublishableKey> createPublishableKeyAsync(PublishableKeyOptions options) {
    if (mode != Mode.SERVER) {
      return failed(
          configurationError(
              "A client in client mode cannot mint publishable keys: do it on your server."));
    }
    if (apiKey == null) {
      return failed(
          configurationError("Minting a publishable key needs your API key."));
    }
    return call(
        "/v1/publishable-keys",
        (options == null ? PublishableKeyOptions.defaults() : options).toJson(),
        Detoxify::readPublishableKey);
  }

  /**
   * Scores one piece of text.
   *
   * <p>A text too long for one request is sent in segments (see {@link
   * Builder#splitLongTexts(boolean)}), and each score is the highest among them: a text is as
   * toxic as its worst part. Use {@link #analyzeSegments(String)} for each segment's own scores.
   *
   * @throws DetoxifyException or one of its subclasses
   */
  public AnalyzeResult analyze(String text) {
    return await(analyzeAsync(text));
  }

  /**
   * Scores one piece of text as {@link #analyze(String)} does, with what this call says for
   * itself: its model, say ({@link AnalyzeOptions#model(String)}).
   *
   * @throws DetoxifyException or one of its subclasses
   */
  public AnalyzeResult analyze(String text, AnalyzeOptions options) {
    return await(analyzeAsync(text, options));
  }

  /**
   * Scores one piece of text, without blocking, as {@link #analyze(String)} does. The future
   * fails with a {@link DetoxifyException} (or one of its subclasses).
   */
  public CompletableFuture<AnalyzeResult> analyzeAsync(String text) {
    return analyzeAsync(text, AnalyzeOptions.defaults());
  }

  /**
   * Scores one piece of text, without blocking, as {@link #analyze(String, AnalyzeOptions)}
   * does. The future fails with a {@link DetoxifyException} (or one of its subclasses).
   */
  public CompletableFuture<AnalyzeResult> analyzeAsync(String text, AnalyzeOptions options) {
    return analyzeSegmentsAsync(text, options).thenApply(Detoxify::worstOf);
  }

  /**
   * Scores a text segment by segment: one result for each segment it was sent in, in order.
   * Always a list, of one result when the text fits in one request (or {@link
   * Builder#splitLongTexts(boolean)} is off). Segments are sent one after another; the first
   * error is thrown and nothing more is sent.
   *
   * @throws DetoxifyException or one of its subclasses
   */
  public List<AnalyzeResult> analyzeSegments(String text) {
    return await(analyzeSegmentsAsync(text));
  }

  /**
   * Scores a text segment by segment as {@link #analyzeSegments(String)} does, with what this
   * call says for itself: its model, say ({@link AnalyzeOptions#model(String)}).
   *
   * @throws DetoxifyException or one of its subclasses
   */
  public List<AnalyzeResult> analyzeSegments(String text, AnalyzeOptions options) {
    return await(analyzeSegmentsAsync(text, options));
  }

  /**
   * Scores a text segment by segment, without blocking, as {@link #analyzeSegments(String)}
   * does. The future fails with a {@link DetoxifyException} (or one of its subclasses).
   */
  public CompletableFuture<List<AnalyzeResult>> analyzeSegmentsAsync(String text) {
    return analyzeSegmentsAsync(text, AnalyzeOptions.defaults());
  }

  /**
   * Scores a text segment by segment, without blocking, as {@link #analyzeSegments(String,
   * AnalyzeOptions)} does. The future fails with a {@link DetoxifyException} (or one of its
   * subclasses).
   */
  public CompletableFuture<List<AnalyzeResult>> analyzeSegmentsAsync(
      String text, AnalyzeOptions options) {
    if (text == null) throw new NullPointerException("analyze() takes the text to analyze.");
    String named;

    try {
      named = options == null ? null : checkedModel(options.getModel());
    } catch (DetoxifyException e) {
      return failed(e);
    }
    // The model in force: the call's, else the client's, else none.
    String inForce = named != null ? named : model;
    List<String> segments =
        splitLongTexts
            ? Segments.of(text, maxTextLengthOf(inForce))
            : Collections.singletonList(text);

    return analyzeFrom(segments, inForce, 0, new ArrayList<>(segments.size()));
  }

  private static <T> T await(CompletableFuture<T> future) {
    try {
      return future.join();
    } catch (CompletionException e) {
      if (e.getCause() instanceof RuntimeException) throw (RuntimeException) e.getCause();
      throw e;
    }
  }

  /** The segments from {@code from} on, one after another, added to {@code results}. */
  private CompletableFuture<List<AnalyzeResult>> analyzeFrom(
      List<String> segments, String model, int from, List<AnalyzeResult> results) {
    for (int at = from; at < segments.size(); at++) {
      CompletableFuture<AnalyzeResult> one = analyzeOne(segments.get(at), model);
      int next = at + 1;

      // Only a segment that has to wait is chained: a very long text answered from the cache
      // would otherwise nest a call per segment.
      if (!one.isDone() || one.isCompletedExceptionally()) {
        return one.thenCompose(
            result -> {
              results.add(result);
              return analyzeFrom(segments, model, next, results);
            });
      }
      results.add(one.join());
    }
    return CompletableFuture.completedFuture(results);
  }

  /**
   * The first segment's model and, for each score it has, the highest among the segments that
   * have it.
   */
  static AnalyzeResult worstOf(List<AnalyzeResult> results) {
    AnalyzeResult first = results.get(0);
    // One segment's result is returned as it is: results cannot be changed, so the cache's may
    // be shared.
    if (results.size() == 1) return first;
    double toxicity = first.getScores().getToxicity();
    // Only the scores the model has: one it does not return stays absent.
    Double[] highest = first.getScores().others();

    for (AnalyzeResult result : results) {
      Double[] values = result.getScores().others();

      toxicity = Math.max(toxicity, result.getScores().getToxicity());
      for (int i = 0; i < values.length; i++) {
        if (highest[i] != null && values[i] != null && values[i] > highest[i]) {
          highest[i] = values[i];
        }
      }
    }
    return new AnalyzeResult(
        first.getModel(),
        Scores.of(
            toxicity, highest[0], highest[1], highest[2], highest[3], highest[4], highest[5]));
  }

  /** One request's worth of text: from the cache, or from the API with retries. */
  private CompletableFuture<AnalyzeResult> analyzeOne(String text, String model) {
    if (store != null) return analyzeStored(text, model);
    String key = memoryKey(text, model);

    if (cache != null) {
      AnalyzeResult cached = cache.get(key);
      if (cached != null) return CompletableFuture.completedFuture(cached);
    }
    CompletableFuture<AnalyzeResult> result =
        call("/v1/analyze", analyzeBody(text, model), Detoxify::readResult);
    if (cache == null) return result;
    return result.thenApply(
        analyzed -> {
          cache.put(key, analyzed);
          return analyzed;
        });
  }

  /**
   * One request's worth of text with a store: what the store holds, or else the API's answer,
   * kept there before it is returned. The store cannot fail either step.
   */
  private CompletableFuture<AnalyzeResult> analyzeStored(String text, String model) {
    String key = StoreCache.key(baseUrl, text, model);

    return store
        .get(key)
        .thenCompose(
            cached ->
                cached != null
                    ? CompletableFuture.completedFuture(cached)
                    : call("/v1/analyze", analyzeBody(text, model), Detoxify::readResult)
                        .thenCompose(
                            result -> store.set(key, result).thenApply(ignored -> result)));
  }

  /** The request's body. No model named is no {@code model} sent: the request it always was. */
  private static String analyzeBody(String text, String model) {
    return "{\"text\":"
        + Json.quote(text)
        + (model == null ? "" : ",\"model\":" + Json.quote(model))
        + "}";
  }

  /**
   * The memory cache's key: one model's result for a text is never another's, nor no model's.
   * The model's length comes first so that no text can be mistaken for a model and a text.
   */
  static String memoryKey(String text, String model) {
    return model == null ? "-" + text : model.length() + ":" + model + text;
  }

  /** A model's name as given, or null for none; an empty one is a mistake in the setup. */
  private static String checkedModel(String model) {
    if (model != null && model.isEmpty()) {
      throw configurationError("model must be the name of a model, such as \"textdetox\".");
    }
    return model;
  }

  /** One call to the API: its attempts, the waits between them, and one change of key. */
  private <T> CompletableFuture<T> call(String path, String body, Function<Object, T> read) {
    return attempt(URI.create(baseUrl + path), body, read, 0, false);
  }

  private <T> CompletableFuture<T> attempt(
      URI url, String body, Function<Object, T> read, int retry, boolean refreshed) {
    return credential()
        .thenCompose(
            credential ->
                transport
                    .post(url, headers(url, credential), body, timeout)
                    .handle(
                        (response, failure) ->
                            failure == null
                                ? interpret(response, read)
                                : Outcome.<T>failed(networkError(failure), true))
                    .thenCompose(
                        outcome -> {
                          if (outcome.result != null) {
                            return CompletableFuture.completedFuture(outcome.result);
                          }
                          // An expired publishable key is not a failure to wait out: get
                          // another and send the request again at once. Once for each call, so
                          // a server handing out dead keys ends in its error, not in a loop.
                          if ("publishable_key_expired".equals(outcome.error.getCode())
                              && provider != null
                              && credential != null
                              && !refreshed) {
                            return replaceKey(credential)
                                .thenCompose(ignored -> attempt(url, body, read, retry, true));
                          }
                          if (!outcome.retry || retry >= maxRetries) {
                            return Detoxify.<T>failed(outcome.error);
                          }
                          return waiter
                              .after(delay(outcome.error, retry))
                              .thenCompose(
                                  ignored -> attempt(url, body, read, retry + 1, refreshed));
                        }));
  }

  /** One attempt's headers. Made anew each time: a device's proof is good for one request. */
  private Map<String, String> headers(URI url, String credential) {
    Map<String, String> headers = new LinkedHashMap<>();

    headers.put("accept", "application/json");
    headers.put("content-type", "application/json");
    headers.put(
        "user-agent",
        "detoxify-sh-java/" + VERSION + " (" + RUNTIME + ")");
    if (credential != null) headers.put("authorization", "Bearer " + credential);
    if (credential != null && deviceKey != null) {
      try {
        headers.put("dpop", deviceKey.proof("POST", url, credential));
      } catch (GeneralSecurityException e) {
        throw new DetoxifyException(
            "The device key could not sign the request.",
            "invalid_configuration",
            null,
            null,
            null,
            null,
            e);
      }
    }
    return headers;
  }

  /** The key to send: the API key, or the publishable key, fetched if there is none yet. */
  private CompletableFuture<String> credential() {
    if (mode == Mode.SERVER || provider == null) {
      return CompletableFuture.completedFuture(mode == Mode.SERVER ? apiKey : publishableKey);
    }
    return currentOrFetchedKey(null);
  }

  /** Fetches a key to replace {@code stale}, unless a call beside this one already has. */
  private CompletableFuture<String> replaceKey(String stale) {
    return currentOrFetchedKey(stale);
  }

  /**
   * The publishable key in use, unless it is {@code stale} or there is none: then the one the
   * provider returns. Calls in flight together share one fetch.
   */
  private CompletableFuture<String> currentOrFetchedKey(String stale) {
    CompletableFuture<String> fetching;

    synchronized (keyLock) {
      if (publishableKey != null && publishableKey.equals(stale)) publishableKey = null;
      if (publishableKey != null) return CompletableFuture.completedFuture(publishableKey);
      if (fetchingKey != null) return fetchingKey;
      fetching = new CompletableFuture<>();
      fetchingKey = fetching;
    }
    // On another thread: the provider usually blocks on a request to your server, and the
    // thread asking may be the HTTP client's own, or a caller of analyzeAsync.
    CompletableFuture.runAsync(
        () -> {
          String key = null;
          Throwable failure = null;

          try {
            key = checkedPublishableKey(provider.get());
          } catch (Throwable thrown) {
            failure = thrown;
          }
          // A failed fetch is not kept: the next call asks again.
          synchronized (keyLock) {
            if (failure == null) publishableKey = key;
            fetchingKey = null;
          }
          if (failure == null) fetching.complete(key);
          else fetching.completeExceptionally(failure);
        });
    return fetching;
  }

  /** A publishable key as given or fetched, or the reason it cannot be one. */
  private static String checkedPublishableKey(String key) {
    if (key == null || key.isEmpty()) {
      throw configurationError("The publishable key must be a string (dtxp_\u2026).");
    }
    if (key.startsWith(API_KEY_PREFIX)) {
      throw configurationError(
          "That is an API key, not a publishable key. An API key must never reach an app on"
              + " someone else's device: have your server mint a publishable key"
              + " (createPublishableKey) and send that.");
    }
    return key;
  }

  /** A mistake in how the client was set up, found before anything is sent. */
  private static DetoxifyException configurationError(String message) {
    return new DetoxifyException(message, "invalid_configuration", null, null, null, null, null);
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
    boolean timedOut = transport.timedOut(cause);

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
  private static <T> Outcome<T> interpret(
      Transport.Response response, Function<Object, T> read) {
    int status = response.status;
    Integer retryAfter = parseRetryAfter(response.retryAfter);
    Object json;

    try {
      json = Json.parse(response.body);
    } catch (IllegalArgumentException e) {
      json = null;
    }

    if (status == 200) {
      T result = read.apply(json);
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
      case "publishable_key_expired":
        return new AuthenticationException(message, code, status, details, helpUrl, retryAfter, null);
      case "key_not_allowed":
      case "model_not_allowed":
        return new PermissionDeniedException(
            message, code, status, details, helpUrl, retryAfter, null);
      case "publishable_key_exhausted":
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

  /**
   * The API's answer to analyze, checked; null when it is not one. The default model must have
   * its six scores. Any other must have toxicity. Either has whichever of the rest it sent as
   * numbers.
   */
  static AnalyzeResult readResult(Object json) {
    if (!(json instanceof Map)) return null;
    Map<?, ?> fields = (Map<?, ?>) json;
    Object model = fields.get("model");
    Object scores = fields.get("scores");

    if (!(model instanceof String) || !(scores instanceof Map)) return null;
    boolean original = ORIGINAL_MODEL.equals(model);
    Double[] values = new Double[SCORE_FIELDS.length];

    for (int i = 0; i < SCORE_FIELDS.length; i++) {
      Object value = ((Map<?, ?>) scores).get(SCORE_FIELDS[i]);

      if (value instanceof Double) values[i] = (Double) value;
      else if (i == 0 || (original && i < ORIGINAL_SCORE_FIELDS)) return null;
    }
    return new AnalyzeResult(
        (String) model,
        Scores.of(
            values[0], values[1], values[2], values[3], values[4], values[5], values[6]));
  }

  private static PublishableKey readPublishableKey(Object json) {
    if (!(json instanceof Map)) return null;
    Map<?, ?> fields = (Map<?, ?>) json;
    Object id = fields.get("id");
    Object key = fields.get("publishable_key");
    Object expiresAt = fields.get("expires_at");
    Object origins = fields.get("allowed_origins");
    Object deviceKey = fields.get("device_key");
    Object maxUnits = fields.get("max_units");
    Object label = fields.get("label");

    if (!(id instanceof String) || !(key instanceof String) || !(expiresAt instanceof String)) {
      return null;
    }
    List<String> allowedOrigins = null;

    if (origins instanceof List) {
      allowedOrigins = new ArrayList<>();
      for (Object origin : (List<?>) origins) {
        if (origin instanceof String) allowedOrigins.add((String) origin);
      }
    }
    return new PublishableKey(
        (String) id,
        (String) key,
        (String) expiresAt,
        allowedOrigins,
        deviceKey instanceof String ? (String) deviceKey : null,
        maxUnits instanceof Double ? Long.valueOf(((Double) maxUnits).longValue()) : null,
        label instanceof String ? (String) label : null);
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

  private static final class Outcome<T> {
    final T result;
    final DetoxifyException error;
    final boolean retry;

    private Outcome(T result, DetoxifyException error, boolean retry) {
      this.result = result;
      this.error = error;
      this.retry = retry;
    }

    static <T> Outcome<T> of(T result) {
      return new Outcome<>(result, null, false);
    }

    static <T> Outcome<T> failed(DetoxifyException error, boolean retry) {
      return new Outcome<>(null, error, retry);
    }
  }

  /** Settings for a {@link Detoxify} client. */
  public static final class Builder {
    private Mode mode;
    private boolean modeSet;
    private String apiKey;
    private boolean apiKeySet;
    private String publishableKey;
    private Supplier<String> publishableKeyProvider;
    private Function<DeviceKey, String> deviceKeyProvider;
    private DeviceKey deviceKey;
    private String model;
    private String baseUrl = DEFAULT_BASE_URL;
    private Duration timeout = Duration.ofSeconds(30);
    private int maxRetries = 2;
    /** A java.net.http.HttpClient, held untyped so that this class names no such type. */
    private Object httpClient;
    private Transport transport;
    private Function<String, String> environment = System::getenv;
    private Function<String, String> property = System::getProperty;
    private Waiter waiter = REAL_TIME;
    private CacheOptions cache = CacheOptions.defaults();
    private CacheStore cacheStore;
    private Duration cacheTimeout = StoreCache.DEFAULT_TIMEOUT;
    private BiConsumer<Throwable, CacheOperation> onCacheError;
    private boolean splitLongTexts = true;

    private Builder() {}

    /**
     * {@link Mode#SERVER} or {@link Mode#CLIENT}. In client mode, which is for an app on
     * someone else's device, the client never reads {@code DETOXIFY_API_KEY}, refuses an API
     * key wherever one is given to it, and cannot mint.
     *
     * <p>Left unset, it is {@code CLIENT} for a client given a publishable key or a device key,
     * and for any client on Android; otherwise {@code SERVER}. Set it only to say otherwise.
     */
    public Builder mode(Mode mode) {
      this.mode = mode;
      this.modeSet = true;
      return this;
    }

    /**
     * Server mode. Your API key ({@code dtx_…}). Defaults to the {@code DETOXIFY_API_KEY}
     * environment variable; null calls without a key, with the small anonymous allowance.
     */
    public Builder apiKey(String apiKey) {
      this.apiKey = apiKey;
      this.apiKeySet = true;
      return this;
    }

    /**
     * Client mode. A publishable key ({@code dtxp_…}) from your server. When it expires, calls
     * fail with an {@link AuthenticationException} ({@code publishable_key_expired}); give a
     * function instead ({@link #publishableKey(Supplier)}) to have it replaced.
     */
    public Builder publishableKey(String publishableKey) {
      this.publishableKey = publishableKey;
      this.publishableKeyProvider = null;
      this.deviceKeyProvider = null;
      return this;
    }

    /**
     * Client mode. A function that fetches a publishable key, usually from a route on your own
     * server that calls {@link Detoxify#createPublishableKey(PublishableKeyOptions)}. It is
     * called before the first request, and again when the API says the key has expired; the
     * request is then sent again with the new key. Calls made at the same time share one
     * fetch.
     *
     * <p>It may block, and runs on a background thread ({@link CompletableFuture}'s default
     * executor), never on the thread that called {@code analyze}. What it throws is what the
     * call throws.
     */
    public Builder publishableKey(Supplier<String> publishableKey) {
      this.publishableKeyProvider = publishableKey;
      this.deviceKeyProvider = null;
      this.publishableKey = null;
      return this;
    }

    /**
     * Client mode. A function that fetches a publishable key locked to this device: as {@link
     * #publishableKey(Supplier)}, but given the {@link DeviceKey} whose {@link
     * DeviceKey#thumbprint()} your server passes as {@code deviceKey} when it mints. Every
     * request is then signed with that device key, so the publishable key is useless anywhere
     * else. This is the form for an app.
     *
     * <p>The device key is the one given to {@link #deviceKey(DeviceKey)}; without one, the
     * client makes one that lives in memory, so each launch of the app has its own.
     */
    public Builder publishableKey(Function<DeviceKey, String> publishableKey) {
      this.deviceKeyProvider = publishableKey;
      this.publishableKeyProvider = null;
      this.publishableKey = null;
      return this;
    }

    /**
     * Client mode. The device key the publishable key is locked to; each request is then
     * signed with it. See {@link DeviceKey}.
     */
    public Builder deviceKey(DeviceKey deviceKey) {
      this.deviceKey = deviceKey;
      return this;
    }

    /**
     * The model to score with, for every call that does not name one itself ({@link
     * AnalyzeOptions#model(String)}): {@code textdetox}, say, which reads many languages,
     * returns only {@code toxicity}, needs a paid plan and costs more units. Default: none,
     * which is the API's default model ({@code original}).
     */
    public Builder model(String model) {
      this.model = model;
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

    /**
     * An {@link java.net.http.HttpClient} of your own, for a proxy or other settings. Not on
     * Android, which has no such class; requests there go through {@link
     * java.net.HttpURLConnection}.
     */
    public Builder httpClient(java.net.http.HttpClient httpClient) {
      this.httpClient = httpClient;
      return this;
    }

    /**
     * How many results to keep in memory, and for how long. Default {@link
     * CacheOptions#defaults()}: 1000 results, each kept six hours. {@link
     * CacheOptions#disabled()} (or null) keeps none. Takes the place of a store given to {@link
     * #cacheStore(CacheStore)}.
     */
    public Builder cache(CacheOptions cache) {
      this.cache = cache == null ? CacheOptions.disabled() : cache;
      this.cacheStore = null;
      return this;
    }

    /**
     * Keeps results in a store, in place of memory, so that every process sharing the store
     * shares them: {@link RedisCacheStore}, {@link SqlCacheStore}, or a {@link CacheStore} of
     * your own. Each result is kept six hours unless the store says otherwise. Null goes back
     * to memory.
     *
     * <p>A store never fails a call. If a read throws or takes longer than {@link
     * #cacheTimeout(Duration)}, the client calls the API; if a write does, the result is not
     * kept. The store is called on the client's own background threads, never on the thread
     * that called {@code analyze}.
     */
    public Builder cacheStore(CacheStore cacheStore) {
      this.cacheStore = cacheStore;
      return this;
    }

    /**
     * How long one read or write of a cache store may take. Default 250 milliseconds. Past it
     * a read is a miss and a write is dropped.
     *
     * @throws IllegalArgumentException if {@code cacheTimeout} is not more than 0
     */
    public Builder cacheTimeout(Duration cacheTimeout) {
      if (cacheTimeout == null || cacheTimeout.isZero() || cacheTimeout.isNegative()) {
        throw new IllegalArgumentException("cacheTimeout must be more than 0.");
      }
      this.cacheTimeout = cacheTimeout;
      return this;
    }

    /**
     * Told when a cache store throws or is too slow, with what went wrong and which operation
     * it was. Nothing is logged otherwise. It runs on a background thread, and what it throws
     * is ignored.
     */
    public Builder onCacheError(BiConsumer<Throwable, CacheOperation> onCacheError) {
      this.onCacheError = onCacheError;
      return this;
    }

    /**
     * Sends a text longer than the model takes in one request ({@link
     * Detoxify#MAX_TEXT_LENGTHS}) as several, cut between sentences where it can be. Default
     * true. Each segment is a request of its own, and is charged as one. With false a long
     * text is sent whole and the API refuses it ({@link InvalidRequestException}).
     */
    public Builder splitLongTexts(boolean splitLongTexts) {
      this.splitLongTexts = splitLongTexts;
      return this;
    }

    Builder environment(Function<String, String> environment) {
      this.environment = environment;
      return this;
    }

    Builder property(Function<String, String> property) {
      this.property = property;
      return this;
    }

    Builder transport(Transport transport) {
      this.transport = transport;
      return this;
    }

    Builder waiter(Waiter waiter) {
      this.waiter = waiter;
      return this;
    }

    /**
     * @throws DetoxifyException with the code {@code invalid_configuration} for a setup the
     *     client refuses: an API key in client mode, a publishable key in server mode, or a
     *     model with no name
     */
    public Detoxify build() {
      return new Detoxify(this);
    }
  }
}

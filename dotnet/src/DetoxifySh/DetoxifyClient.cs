using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;

namespace DetoxifySh
{
    /// <summary>The Detoxify API, as an interface to mock in tests of your own code.</summary>
    public interface IDetoxifyClient
    {
        /// <summary>
        /// Scores one piece of text. Throws a <see cref="DetoxifyException"/> (or a subclass).
        /// </summary>
        /// <remarks>
        /// A text too long for one request is sent in segments (see <see cref="DetoxifyOptions.SplitLongTexts"/>),
        /// and each score is the highest among them: a text is as toxic as its worst part. Use
        /// <see cref="AnalyzeSegmentsAsync(string, CancellationToken)"/> for each segment's own scores.
        /// </remarks>
        Task<AnalyzeResult> AnalyzeAsync(string text, CancellationToken cancellationToken = default);

        /// <summary>
        /// Scores one piece of text as <paramref name="options"/> say: with a model of this call's own,
        /// in place of the client's (<see cref="DetoxifyOptions.Model"/>).
        /// </summary>
        Task<AnalyzeResult> AnalyzeAsync(string text, AnalyzeOptions? options, CancellationToken cancellationToken = default);

        /// <summary>
        /// Scores a text segment by segment: one result for each segment it was sent in, in order.
        /// Always a list, of one result when the text fits in one request (or
        /// <see cref="DetoxifyOptions.SplitLongTexts"/> is off). Segments are sent one after another;
        /// the first error is thrown and nothing more is sent.
        /// </summary>
        Task<IReadOnlyList<AnalyzeResult>> AnalyzeSegmentsAsync(string text, CancellationToken cancellationToken = default);

        /// <summary>Scores a text segment by segment as <paramref name="options"/> say: with a model of this call's own.</summary>
        Task<IReadOnlyList<AnalyzeResult>> AnalyzeSegmentsAsync(string text, AnalyzeOptions? options, CancellationToken cancellationToken = default);

        /// <summary>
        /// Server mode. Mints a publishable key for an app or a page to call the API with, so your
        /// API key never leaves your server. Send its <see cref="PublishableKey.Key"/> to the client.
        /// Its calls count against your account exactly as your own do. Minting is free.
        /// </summary>
        Task<PublishableKey> CreatePublishableKeyAsync(PublishableKeyOptions? options = null, CancellationToken cancellationToken = default);

        /// <summary>
        /// Server mode. Hands a text over to be scored later, and returns at once with the id its
        /// result will have. When it is scored, the webhooks of <paramref name="environment"/> are
        /// each sent the result (check a delivery with <see cref="DetoxifyWebhooks"/>);
        /// <see cref="GetResultAsync"/> and <see cref="WaitForResultAsync"/> fetch it by the id.
        /// Needs a paid plan. Costs what analyze costs, once it is scored.
        /// </summary>
        /// <remarks>
        /// The text is sent whole: one longer than the model takes is refused by the API
        /// (<see cref="InvalidRequestException"/>). Use <see cref="SubmitLargeAsync"/> for those.
        /// Nothing is read from or kept in the cache.
        /// </remarks>
        /// <param name="text">The text to score.</param>
        /// <param name="environment">One of your account's environments (<c>production</c>, say): the webhooks you gave it in the console are the ones sent the result.</param>
        /// <param name="options">A model of this call's own, in place of the client's.</param>
        /// <param name="cancellationToken">Cancels the call, including any wait before a retry.</param>
        Task<Submission> SubmitAsync(string text, string environment, AnalyzeOptions? options = null, CancellationToken cancellationToken = default);

        /// <summary>
        /// <see cref="SubmitAsync"/> for a text of any length: a text longer than the model takes is
        /// sent in segments, cut as analyze cuts it, and each segment is a submission of its own,
        /// with its own id and its own delivery. One submission per segment, in order; always a list.
        /// </summary>
        /// <remarks>
        /// Segments are sent one after another. The first error is thrown and nothing more is sent,
        /// but the segments already taken stay taken: they are scored, charged and delivered.
        /// </remarks>
        /// <param name="text">The text to score.</param>
        /// <param name="environment">One of your account's environments: the webhooks you gave it in the console are the ones sent each result.</param>
        /// <param name="options">A model of this call's own, in place of the client's.</param>
        /// <param name="cancellationToken">Cancels the call, including any wait before a retry.</param>
        Task<IReadOnlyList<Submission>> SubmitLargeAsync(string text, string environment, AnalyzeOptions? options = null, CancellationToken cancellationToken = default);

        /// <summary>
        /// Server mode. The result of an asynchronous call, by the id <see cref="SubmitAsync"/>
        /// answered with: pending, completed with the scores, or failed with why. A failed result is
        /// returned, not thrown. An id that is not yours, or is no longer kept (three days after
        /// your last call for it), throws a <see cref="DetoxifyException"/> of code <c>not_found</c>. Free.
        /// </summary>
        Task<AsyncResult> GetResultAsync(string id, CancellationToken cancellationToken = default);

        /// <summary>
        /// Server mode. Asks for a result until it is no longer pending, and returns it: completed
        /// or failed. It asks at once, then after half a second, then after twice as long each time
        /// up to five seconds. If the waits would add up to more than <paramref name="timeout"/>
        /// (60 seconds when null), it throws a <see cref="DetoxifyException"/> of code
        /// <c>wait_timeout</c>: the result may still come, so ask again later or rely on your webhook.
        /// </summary>
        Task<AsyncResult> WaitForResultAsync(string id, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    }

    /// <summary>
    /// The Detoxify API.
    /// </summary>
    /// <example>
    /// <code>
    /// using var detoxify = new DetoxifyClient(); // reads DETOXIFY_API_KEY
    /// var result = await detoxify.AnalyzeAsync("You are a wonderful person");
    /// var toxicity = result.Scores.Toxicity;
    /// </code>
    /// </example>
    /// <remarks>
    /// Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
    /// network failures) are retried, waiting as the API asks or backing off. A call the API served
    /// but whose answer was lost on the way back is charged again when retried. In ASP.NET Core,
    /// register it with <c>services.AddDetoxify(...)</c> rather than constructing it.
    ///
    /// Results are kept in memory (see <see cref="DetoxifyOptions.Cache"/>), so analyzing the same
    /// text again neither calls the API nor is charged. Errors are never kept. Give a
    /// <see cref="DetoxifyOptions.CacheStore"/> to keep them where other processes can read them.
    ///
    /// In an app on a person's device, never use your API key. Your server mints a short-lived
    /// publishable key (<see cref="CreatePublishableKeyAsync"/>), and the app uses that: give it a
    /// <see cref="DetoxifyOptions.PublishableKeyProvider"/>, which also puts the client in
    /// client mode (<see cref="DetoxifyOptions.Mode"/> is there to say otherwise).
    /// </remarks>
    public sealed class DetoxifyClient : IDetoxifyClient, IDisposable
    {
        /// <summary>This library's version, sent in its User-Agent: the one in the repository's VERSION.</summary>
        public const string Version = "2.1.1";

        /// <summary>
        /// The longest text the API takes in one request, in UTF-16 code units (a string's <c>Length</c>),
        /// when no model is named.
        /// </summary>
        public const int MaxTextLength = 12_000;

        /// <summary>The longest text each model takes. A model that costs more to run takes less at once.</summary>
        public static IReadOnlyDictionary<string, int> MaxTextLengths { get; } = new Dictionary<string, int>(StringComparer.Ordinal)
        {
            [DefaultModel] = MaxTextLength,
            ["unbiased"] = 2_000,
            ["multilingual"] = 12_000,
            ["textdetox"] = 1_500,
            ["granite"] = 12_000,
        };

        // The model the API scores with when a request names none, so the two are one to a cache.
        internal const string DefaultModel = "original";

        // Codes that may succeed if the same call is made again.
        private static readonly HashSet<string> RetriedCodes = new HashSet<string>
        {
            "rate_limited", "overloaded", "auth_unavailable", "metering_unavailable", "analysis_failed", "analysis_timeout",
        };

        private static readonly string[] ScoreFields =
        {
            "toxicity", "severe_toxicity", "obscene", "threat", "insult", "identity_attack", "sexual_explicit",
        };

        // The longest wait a Retry-After can ask for; a longer one is waited this long.
        private const int MaxRetryAfterSeconds = 60;

        /// <summary>How long <see cref="WaitForResultAsync"/> waits for a result unless told otherwise.</summary>
        public static readonly TimeSpan DefaultWaitTimeout = TimeSpan.FromSeconds(60);

        // The waits between WaitForResultAsync's asks: half a second, doubling, never over five.
        private const double FirstWaitSeconds = 0.5;
        private const double LongestWaitSeconds = 5;

        private static readonly Random Jitter = new Random();

        private readonly HttpClient _http;
        private readonly bool _ownsHttp;
        private readonly DetoxifyMode _mode;
        private readonly string? _apiKey;
        // Client mode: the publishable key in use and how to get another, and what signs each request.
        private readonly DetoxifyPublishableKeys _keys;
        private readonly DeviceKey? _deviceKey;
        private readonly string? _model;
        private readonly Uri _endpoint;
        private readonly Uri _publishableKeysEndpoint;
        private readonly TimeSpan _timeout;
        private readonly int _maxRetries;
        private readonly bool _splitLongTexts;
        private readonly DetoxifyResultCache _cache;
        // The address as results are keyed by it in a store, and the store's limits.
        private readonly string _baseUrl = "";
        private readonly TimeSpan _cacheTimeout;
        private readonly Action<Exception, DetoxifyCacheOperation>? _onCacheError;

        /// <summary>A client with its own connection pool. Dispose it when done, or keep one for the app's life.</summary>
        public DetoxifyClient(DetoxifyOptions? options = null)
            : this(new HttpClient { Timeout = System.Threading.Timeout.InfiniteTimeSpan }, options ?? new DetoxifyOptions(), null, null, ownsHttp: true)
        {
        }

        /// <summary>A client on an <see cref="HttpClient"/> of your own, which it does not dispose.</summary>
        public DetoxifyClient(HttpClient httpClient, DetoxifyOptions options)
            : this(httpClient, options, null, null, ownsHttp: false)
        {
        }

        /// <summary>A client of <c>IHttpClientFactory</c> with a cache of its own.</summary>
        public DetoxifyClient(HttpClient httpClient, IOptions<DetoxifyOptions> options)
            : this(httpClient, options.Value, null, null, ownsHttp: false)
        {
        }

        /// <summary>A client of <c>IHttpClientFactory</c> that shares a cache, with publishable keys of its own.</summary>
        public DetoxifyClient(HttpClient httpClient, IOptions<DetoxifyOptions> options, DetoxifyResultCache cache)
            : this(httpClient, options.Value, cache ?? throw new ArgumentNullException(nameof(cache)), null, ownsHttp: false)
        {
        }

        /// <summary>
        /// The constructor <c>AddDetoxify</c> uses, through <c>IHttpClientFactory</c>. The factory makes a
        /// client per use, so the cache is a singleton they share, and so is the publishable key
        /// a client in client mode has fetched.
        /// </summary>
        [ActivatorUtilitiesConstructor]
        public DetoxifyClient(HttpClient httpClient, IOptions<DetoxifyOptions> options, DetoxifyResultCache cache, DetoxifyPublishableKeys publishableKeys)
            : this(
                httpClient,
                options.Value,
                cache ?? throw new ArgumentNullException(nameof(cache)),
                publishableKeys ?? throw new ArgumentNullException(nameof(publishableKeys)),
                ownsHttp: false)
        {
        }

        private DetoxifyClient(HttpClient httpClient, DetoxifyOptions options, DetoxifyResultCache? cache, DetoxifyPublishableKeys? keys, bool ownsHttp)
        {
            _http = httpClient ?? throw new ArgumentNullException(nameof(httpClient));
            _ownsHttp = ownsHttp;
            try
            {
                _mode = options.ResolvedMode;
                _apiKey = CheckedApiKey(options);
                _keys = keys ?? new DetoxifyPublishableKeys(options);
                _deviceKey = options.DeviceKey;
                _model = CheckedModel(options.Model);
                var baseUrl = options.BaseUrl.TrimEnd('/');
                _endpoint = new Uri(baseUrl + "/v1/analyze");
                _publishableKeysEndpoint = new Uri(baseUrl + "/v1/publishable-keys");
                _timeout = options.Timeout;
                _maxRetries = options.MaxRetries;
                _splitLongTexts = options.SplitLongTexts;
                _cache = cache ?? new DetoxifyResultCache(options.Cache, options.CacheStore);
                _baseUrl = baseUrl;
                _cacheTimeout = options.CacheTimeout;
                if (_cacheTimeout <= TimeSpan.Zero || _cacheTimeout.TotalMilliseconds > int.MaxValue)
                {
                    throw new ArgumentOutOfRangeException(nameof(options), _cacheTimeout, "CacheTimeout must be more than zero.");
                }
                _onCacheError = options.OnCacheError;
            }
            catch
            {
                // Settings this client refuses leave nothing behind, its own connection pool included.
                if (ownsHttp) httpClient.Dispose();
                throw;
            }
        }

        // The API key these settings give, or the reason they are refused. No message names a key.
        private static string? CheckedApiKey(DetoxifyOptions options)
        {
            var mode = options.ResolvedMode;
            if (mode != DetoxifyMode.Server && mode != DetoxifyMode.Client)
            {
                throw DetoxifyException.Configuration("Mode must be DetoxifyMode.Server or DetoxifyMode.Client.");
            }

            // In client mode this reads only what was set: the options never look at the environment there.
            var apiKey = string.IsNullOrEmpty(options.ApiKey) ? null : options.ApiKey;
            if (mode == DetoxifyMode.Client)
            {
                if (apiKey is not null)
                {
                    throw DetoxifyException.Configuration(
                        "An API key must not be used in client mode: anyone using the app could read it. "
                        + "Mint a publishable key on your server (CreatePublishableKeyAsync) and give it as PublishableKey.");
                }
                return null;
            }

            if (apiKey is not null && apiKey.StartsWith(DetoxifyPublishableKeys.PublishableKeyPrefix, StringComparison.Ordinal))
            {
                throw DetoxifyException.Configuration(
                    "A publishable key is for client mode: give it as PublishableKey, not as ApiKey.");
            }
            if (!string.IsNullOrEmpty(options.PublishableKey) || options.PublishableKeyProvider is not null || options.DeviceKey is not null)
            {
                throw DetoxifyException.Configuration(
                    "PublishableKey, PublishableKeyProvider and DeviceKey are for client mode: do not set Mode = DetoxifyMode.Server with them.");
            }
            return apiKey;
        }

        // A model's name as given, or null for none. An empty one is a mistake in the setup.
        private static string? CheckedModel(string? model)
        {
            if (model is null) return null;
            if (model.Length == 0) throw DetoxifyException.Configuration("Model must be the name of a model, such as \"textdetox\".");
            return model;
        }

        /// <summary>How to wait before a retry. Replaced in tests so that no real time passes.</summary>
        internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

        /// <summary>The address calls go to.</summary>
        public Uri Endpoint => _endpoint;

        /// <summary>The model calls are scored with unless they name one; null for the API's default.</summary>
        public string? Model => _model;

        /// <summary>Whether this client runs on your server or on a person's device.</summary>
        public DetoxifyMode Mode => _mode;

        /// <inheritdoc />
        public override string ToString() => $"DetoxifyClient {{ Endpoint = {_endpoint} }}";

        /// <inheritdoc />
        public Task<AnalyzeResult> AnalyzeAsync(string text, CancellationToken cancellationToken = default) =>
            AnalyzeAsync(text, null, cancellationToken);

        /// <inheritdoc />
        public async Task<AnalyzeResult> AnalyzeAsync(string text, AnalyzeOptions? options, CancellationToken cancellationToken = default)
        {
            var results = await AnalyzeSegmentsAsync(text, options, cancellationToken).ConfigureAwait(false);
            var first = results[0];
            if (results.Count == 1) return first;

            // Results cannot be changed, so the cache's own are safe to hand out; this one is new.
            // Only the scores the model has: one the first segment lacks stays absent.
            double? Highest(Func<Scores, double?> score) =>
                score(first.Scores) is null ? null : results.Max(result => score(result.Scores));
            return new AnalyzeResult(first.Model, new Scores(
                results.Max(result => result.Scores.Toxicity),
                Highest(scores => scores.SevereToxicity),
                Highest(scores => scores.Obscene),
                Highest(scores => scores.Threat),
                Highest(scores => scores.Insult),
                Highest(scores => scores.IdentityAttack),
                Highest(scores => scores.SexualExplicit)));
        }

        /// <inheritdoc />
        public Task<IReadOnlyList<AnalyzeResult>> AnalyzeSegmentsAsync(string text, CancellationToken cancellationToken = default) =>
            AnalyzeSegmentsAsync(text, null, cancellationToken);

        /// <inheritdoc />
        public async Task<IReadOnlyList<AnalyzeResult>> AnalyzeSegmentsAsync(string text, AnalyzeOptions? options, CancellationToken cancellationToken = default)
        {
            if (text is null) throw new ArgumentNullException(nameof(text));
            var model = CheckedModel(options?.Model) ?? _model;
            var segments = _splitLongTexts ? Segments.Of(text, Segments.LimitOf(model)) : new[] { text };
            var results = new List<AnalyzeResult>(segments.Count);

            // One after another, never together: an error on one must stop the rest being sent (and charged).
            foreach (var segment in segments)
            {
                results.Add(await AnalyzeOneAsync(segment, model, cancellationToken).ConfigureAwait(false));
            }
            return results;
        }

        /// <inheritdoc />
        public async Task<PublishableKey> CreatePublishableKeyAsync(PublishableKeyOptions? options = null, CancellationToken cancellationToken = default)
        {
            if (_mode != DetoxifyMode.Server)
            {
                throw DetoxifyException.Configuration("A client in client mode cannot mint publishable keys: do it on your server.");
            }
            if (_apiKey is null)
            {
                throw DetoxifyException.Configuration("Minting a publishable key needs your API key.");
            }

            // Only what was asked for is sent, so the API's own defaults apply to the rest.
            using var stream = new MemoryStream();
            using (var writer = new Utf8JsonWriter(stream))
            {
                writer.WriteStartObject();
                if (options?.ExpiresIn is TimeSpan expiresIn) writer.WriteNumber("expires_in", (long)Math.Ceiling(expiresIn.TotalSeconds));
                if (options?.AllowedOrigins is { } origins)
                {
                    writer.WriteStartArray("allowed_origins");
                    foreach (var origin in origins) writer.WriteStringValue(origin);
                    writer.WriteEndArray();
                }
                if (options?.DeviceKey is { } deviceKey) writer.WriteString("device_key", deviceKey);
                if (options?.MaxUnits is long maxUnits) writer.WriteNumber("max_units", maxUnits);
                if (options?.Label is { } label) writer.WriteString("label", label);
                writer.WriteEndObject();
            }
            var request = new ApiRequest(HttpMethod.Post, _publishableKeysEndpoint, Encoding.UTF8.GetString(stream.ToArray()), 200);
            return await CallAsync(request, ReadPublishableKey, cancellationToken).ConfigureAwait(false);
        }

        /// <inheritdoc />
        public async Task<Submission> SubmitAsync(string text, string environment, AnalyzeOptions? options = null, CancellationToken cancellationToken = default)
        {
            var model = Submitting(text, environment, options);
            return await SubmitOneAsync(text, environment, model, cancellationToken).ConfigureAwait(false);
        }

        /// <inheritdoc />
        public async Task<IReadOnlyList<Submission>> SubmitLargeAsync(string text, string environment, AnalyzeOptions? options = null, CancellationToken cancellationToken = default)
        {
            var model = Submitting(text, environment, options);
            // Cut whatever SplitLongTexts says: this is the call for a text that needs cutting.
            var segments = Segments.Of(text, Segments.LimitOf(model));
            var submissions = new List<Submission>(segments.Count);

            // One after another, never together: an error on one must stop the rest being sent.
            foreach (var segment in segments)
            {
                submissions.Add(await SubmitOneAsync(segment, environment, model, cancellationToken).ConfigureAwait(false));
            }
            return submissions;
        }

        /// <inheritdoc />
        public async Task<AsyncResult> GetResultAsync(string id, CancellationToken cancellationToken = default)
        {
            ServerOnly("fetch a result");
            if (id is null) throw new ArgumentNullException(nameof(id));
            if (id.Length == 0) throw new ArgumentException("GetResultAsync takes the result's id.", nameof(id));

            var request = new ApiRequest(HttpMethod.Get, new Uri(_baseUrl + "/v1/results/" + PathSegment(id)), null, 200);
            return await CallAsync(request, ReadAsyncResult, cancellationToken).ConfigureAwait(false);
        }

        /// <inheritdoc />
        public async Task<AsyncResult> WaitForResultAsync(string id, TimeSpan? timeout = null, CancellationToken cancellationToken = default)
        {
            var limit = (timeout ?? DefaultWaitTimeout).TotalSeconds;
            var waited = 0.0;
            for (var wait = FirstWaitSeconds; ; wait = Math.Min(wait * 2, LongestWaitSeconds))
            {
                var result = await GetResultAsync(id, cancellationToken).ConfigureAwait(false);
                if (result.Status != AsyncResultStatus.Pending) return result;

                if (waited + wait > limit)
                {
                    throw new DetoxifyException(
                        $"The result was still pending after {waited.ToString(CultureInfo.InvariantCulture)} seconds of waiting.", "wait_timeout", null);
                }

                cancellationToken.ThrowIfCancellationRequested();
                await Delay(TimeSpan.FromSeconds(wait), cancellationToken).ConfigureAwait(false);
                cancellationToken.ThrowIfCancellationRequested();
                waited += wait;
            }
        }

        // What SubmitAsync and SubmitLargeAsync check before sending anything; the model in force.
        private string? Submitting(string text, string environment, AnalyzeOptions? options)
        {
            ServerOnly("make an asynchronous call");
            if (text is null) throw new ArgumentNullException(nameof(text));
            if (environment is null) throw new ArgumentNullException(nameof(environment));
            if (environment.Length == 0)
            {
                throw new ArgumentException("An asynchronous call takes the environment whose webhooks get the result, such as \"production\".", nameof(environment));
            }
            return CheckedModel(options?.Model) ?? _model;
        }

        private Task<Submission> SubmitOneAsync(string text, string environment, string? model, CancellationToken cancellationToken)
        {
            var fields = new Dictionary<string, string> { ["text"] = text };
            if (model is not null) fields["model"] = model;
            fields["environment"] = environment;
            // Taken, to be answered later. Scores at once (a 200) are not what was asked for.
            return CallAsync(new ApiRequest(HttpMethod.Post, _endpoint, JsonSerializer.Serialize(fields), 202), ReadSubmission, cancellationToken);
        }

        // Asynchronous calls and their results are a server's: the API refuses a publishable key
        // for them, so a client in client mode says so before sending anything.
        private void ServerOnly(string what)
        {
            if (_mode != DetoxifyMode.Server)
            {
                throw DetoxifyException.Configuration($"A client in client mode cannot {what}: do it on your server, with your API key.");
            }
        }

        // An id as one segment of a path, whatever it holds: every byte but letters, digits and
        // -._~ percent-encoded, so no id can name another path. By hand, because what
        // Uri.EscapeDataString leaves alone differs between runtimes.
        internal static string PathSegment(string id)
        {
            const string Hex = "0123456789ABCDEF";
            var segment = new StringBuilder(id.Length);
            foreach (var octet in Encoding.UTF8.GetBytes(id))
            {
                var unreserved = (octet >= 'A' && octet <= 'Z') || (octet >= 'a' && octet <= 'z') || (octet >= '0' && octet <= '9')
                    || octet == '-' || octet == '.' || octet == '_' || octet == '~';
                if (unreserved) segment.Append((char)octet);
                else segment.Append('%').Append(Hex[octet >> 4]).Append(Hex[octet & 15]);
            }
            return segment.ToString();
        }

        // One request to the API: what is sent, and the status that is its answer.
        private readonly struct ApiRequest
        {
            public ApiRequest(HttpMethod method, Uri url, string? body, int ok)
            {
                Method = method;
                Url = url;
                Body = body;
                Ok = ok;
            }

            public HttpMethod Method { get; }

            public Uri Url { get; }

            public string? Body { get; }

            public int Ok { get; }
        }

        // One request's worth of text: from the cache, or from the API.
        private async Task<AnalyzeResult> AnalyzeOneAsync(string text, string? model, CancellationToken cancellationToken)
        {
            if (_cache.Get(text, model) is { } cached) return cached;
            var store = _cache.Store;
            var key = store is null ? "" : CacheCodec.Key(_baseUrl, text, model);
            if (store is not null)
            {
                var kept = await StoreCallAsync(DetoxifyCacheOperation.Get, token => store.GetAsync(key, token).AsTask(), cancellationToken).ConfigureAwait(false);
                // Anything that is not a result is a miss, and is replaced below.
                if (kept is not null && CacheCodec.Decode(kept) is { } shared) return shared;
            }

            // No model named is no "model" sent: the request it always was.
            var fields = new Dictionary<string, string> { ["text"] = text };
            if (model is not null) fields["model"] = model;
            var body = JsonSerializer.Serialize(fields);
            var result = await CallAsync(new ApiRequest(HttpMethod.Post, _endpoint, body, 200), ReadResult, cancellationToken).ConfigureAwait(false);
            _cache.Set(text, model, result);
            if (store is not null)
            {
                // Waited for, up to the limit, so the result is kept before this returns.
                var value = CacheCodec.Encode(result);
                await StoreCallAsync(
                    DetoxifyCacheOperation.Set,
                    async token =>
                    {
                        await store.SetAsync(key, value, DetoxifyCacheOptions.DefaultMaxAge, token).ConfigureAwait(false);
                        return null;
                    },
                    cancellationToken).ConfigureAwait(false);
            }
            return result;
        }

        // One read or write of the store, which may throw, block, or never answer. None of those
        // fails the call: each is a miss (or a result not kept), told to OnCacheError.
        private async Task<string?> StoreCallAsync(DetoxifyCacheOperation operation, Func<CancellationToken, Task<string?>> call, CancellationToken cancellationToken)
        {
            var limit = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            Task<string?>? task = null;
            try
            {
                limit.CancelAfter(_cacheTimeout);
                var token = limit.Token;
                // On another thread, and raced against the limit: a store may ignore the token, and
                // a driver may block the thread it is called on (Microsoft.Data.Sqlite does).
                task = Task.Run(() => call(token));
                var over = Task.Delay(System.Threading.Timeout.InfiniteTimeSpan, token);
                if (await Task.WhenAny(task, over).ConfigureAwait(false) != task)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    throw TookTooLong(operation, null);
                }
                return await task.ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                // The caller gave up. A result already fetched (and charged) is still theirs.
                if (operation == DetoxifyCacheOperation.Get) throw;
                return null;
            }
            catch (Exception error)
            {
                // A store that heeds the token reports the limit as a cancellation.
                if (error is OperationCanceledException && limit.IsCancellationRequested) error = TookTooLong(operation, error);
                try
                {
                    _onCacheError?.Invoke(error, operation);
                }
                catch (Exception)
                {
                    // Reporting a failure must not become one.
                }
                return null;
            }
            finally
            {
                // A call left running may still read the token, so it is disposed of when that ends.
                if (task is null || task.IsCompleted) limit.Dispose();
                else
                {
                    _ = task.ContinueWith(
                        (done, state) =>
                        {
                            _ = done.Exception;
                            ((IDisposable)state!).Dispose();
                        },
                        limit,
                        CancellationToken.None,
                        TaskContinuationOptions.ExecuteSynchronously,
                        TaskScheduler.Default);
                }
            }
        }

        private TimeoutException TookTooLong(DetoxifyCacheOperation operation, Exception? inner) =>
            new TimeoutException($"The cache store's {(operation == DetoxifyCacheOperation.Get ? "get" : "set")} took longer than {_cacheTimeout.TotalMilliseconds} ms.", inner);

        // One call to the API: its attempts, the waits between them, and one change of key.
        private async Task<T> CallAsync<T>(ApiRequest call, Func<JsonElement?, T?> read, CancellationToken cancellationToken)
            where T : class
        {
            var refreshed = false;
            for (var retry = 0; ;)
            {
                var credential = _mode == DetoxifyMode.Server ? _apiKey : await _keys.GetAsync(cancellationToken).ConfigureAwait(false);
                var (result, error, retried) = await AttemptAsync(call, read, credential, cancellationToken).ConfigureAwait(false);
                if (result is not null) return result;

                // An expired publishable key is not a failure to wait out: get another and send the
                // request again at once. Once for each call, so a server handing out dead keys ends
                // in its error, not in a loop.
                if (error!.Code == "publishable_key_expired" && _mode == DetoxifyMode.Client && _keys.CanRefresh && credential is not null && !refreshed)
                {
                    refreshed = true;
                    await _keys.ReplaceAsync(credential, cancellationToken).ConfigureAwait(false);
                    continue;
                }

                if (!retried || retry >= _maxRetries) throw error;
                await Delay(WaitBefore(error, retry), cancellationToken).ConfigureAwait(false);
                retry++;
            }
        }

        private async Task<(T? Result, DetoxifyException? Error, bool Retry)> AttemptAsync<T>(
            ApiRequest call, Func<JsonElement?, T?> read, string? credential, CancellationToken cancellationToken)
            where T : class
        {
            using var request = new HttpRequestMessage(call.Method, call.Url);
            // A request with nothing to say has no body, and so no content type either.
            if (call.Body is not null) request.Content = new StringContent(call.Body, Encoding.UTF8, "application/json");
            request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            request.Headers.TryAddWithoutValidation("User-Agent", $"detoxify-sh-dotnet/{Version} (dotnet/{Environment.Version})");
            if (credential is not null) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", credential);

            // A proof is good for one request, so every attempt signs its own. Signed before the
            // timer starts: it is ours to do, not the API's to answer.
            if (credential is not null && _deviceKey is not null && _mode == DetoxifyMode.Client)
            {
                request.Headers.TryAddWithoutValidation("DPoP", _deviceKey.Proof(call.Method.Method, call.Url, credential));
            }

            using var attempt = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            attempt.CancelAfter(_timeout);

            try
            {
                using var response = await _http.SendAsync(request, attempt.Token).ConfigureAwait(false);
                var content = await response.Content.ReadAsByteArrayAsync().ConfigureAwait(false);
                return Interpret((int)response.StatusCode, RetryAfterOf(response), content, read, call.Ok);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                throw;
            }
            catch (OperationCanceledException e)
            {
                return (null, new NetworkException($"The API did not answer within {_timeout.TotalMilliseconds} ms.", null, null, innerException: e), true);
            }
            catch (HttpRequestException e)
            {
                return (null, new NetworkException("The API could not be reached.", null, null, innerException: e), true);
            }
        }

        private static TimeSpan WaitBefore(DetoxifyException error, int retry)
        {
            if (error.RetryAfter is int seconds) return TimeSpan.FromSeconds(Math.Min(seconds, MaxRetryAfterSeconds));
            double jitter;
            lock (Jitter) jitter = Jitter.NextDouble();
            return TimeSpan.FromSeconds(0.5 * Math.Pow(2, retry) * (0.5 + jitter));
        }

        private static int? RetryAfterOf(HttpResponseMessage response)
        {
            var header = response.Headers.RetryAfter;
            if (header?.Delta is TimeSpan delta) return (int)Math.Ceiling(delta.TotalSeconds);
            if (header?.Date is DateTimeOffset at) return Math.Max(0, (int)Math.Ceiling((at - DateTimeOffset.UtcNow).TotalSeconds));
            return null;
        }

        // What one response means: the result, or the error and whether to retry it.
        private static (T? Result, DetoxifyException? Error, bool Retry) Interpret<T>(int status, int? retryAfter, byte[] content, Func<JsonElement?, T?> read, int ok)
            where T : class
        {
            JsonElement? json = null;
            try
            {
                using var document = JsonDocument.Parse(content);
                json = document.RootElement.Clone();
            }
            catch (JsonException)
            {
            }

            // The one status that is this call's answer. Any other 2xx is not: scores in answer to
            // a submission, or a 202 in answer to analyze, falls through to "unexpected" below.
            if (status == ok)
            {
                var result = read(json);
                return result is not null ? (result, null, false) : (null, Unexpected(status, retryAfter), false);
            }

            if (json is not JsonElement root
                || root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("error", out var error)
                || error.ValueKind != JsonValueKind.Object
                || !error.TryGetProperty("code", out var codeElement) || codeElement.ValueKind != JsonValueKind.String
                || !error.TryGetProperty("message", out var messageElement) || messageElement.ValueKind != JsonValueKind.String)
            {
                return (null, Unexpected(status, retryAfter), status >= 502 && status <= 504);
            }

            var code = codeElement.GetString()!;
            var message = messageElement.GetString()!;
            IReadOnlyList<ErrorDetail>? details = null;
            if (error.TryGetProperty("details", out var detailsElement) && detailsElement.ValueKind == JsonValueKind.Array)
            {
                details = detailsElement.EnumerateArray()
                    .Where(detail => detail.ValueKind == JsonValueKind.Object)
                    .Select(detail => new ErrorDetail(TextOf(detail, "path"), TextOf(detail, "message")))
                    .ToList();
            }
            var helpUrl = error.TryGetProperty("help_url", out var helpElement) && helpElement.ValueKind == JsonValueKind.String
                ? helpElement.GetString()
                : null;

            return (null, ErrorFor(message, code, status, details, helpUrl, retryAfter), RetriedCodes.Contains(code));
        }

        private static string TextOf(JsonElement element, string name) =>
            element.TryGetProperty(name, out var value)
                ? value.ValueKind == JsonValueKind.String ? value.GetString()! : value.ToString()
                : "";

        private static DetoxifyException ErrorFor(string message, string code, int status, IReadOnlyList<ErrorDetail>? details, string? helpUrl, int? retryAfter)
        {
            switch (code)
            {
                case "invalid_request":
                case "payload_too_large":
                    return new InvalidRequestException(message, code, status, details, helpUrl, retryAfter);
                case "unauthorized":
                case "publishable_key_expired":
                    return new AuthenticationException(message, code, status, details, helpUrl, retryAfter);
                case "key_not_allowed":
                case "model_not_allowed":
                case "plan_required":
                    return new PermissionDeniedException(message, code, status, details, helpUrl, retryAfter);
                case "publishable_key_exhausted":
                case "quota_exceeded":
                case "anonymous_quota_exceeded":
                    return new QuotaExceededException(message, code, status, details, helpUrl, retryAfter);
                case "account_suspended":
                    return new AccountSuspendedException(message, code, status, details, helpUrl, retryAfter);
                case "rate_limited":
                    return new RateLimitException(message, code, status, details, helpUrl, retryAfter);
                case "internal_error":
                case "analysis_failed":
                case "overloaded":
                case "auth_unavailable":
                case "metering_unavailable":
                case "analysis_timeout":
                    return new ServiceUnavailableException(message, code, status, details, helpUrl, retryAfter);
                default:
                    return new DetoxifyException(message, code, status, details, helpUrl, retryAfter);
            }
        }

        // The API's answer to analyze, checked; null when it is not one. It must have toxicity,
        // whatever the model, and has whichever of the other scores it sent as numbers.
        internal static AnalyzeResult? ReadResult(JsonElement? json)
        {
            if (json is not JsonElement root
                || root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("model", out var model) || model.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("scores", out var scores) || scores.ValueKind != JsonValueKind.Object)
            {
                return null;
            }
            var name = model.GetString()!;
            var values = new double?[ScoreFields.Length];
            for (var i = 0; i < ScoreFields.Length; i++)
            {
                if (scores.TryGetProperty(ScoreFields[i], out var value) && value.ValueKind == JsonValueKind.Number) values[i] = value.GetDouble();
                else if (i == 0) return null;
            }
            return new AnalyzeResult(name, new Scores(values[0]!.Value, values[1], values[2], values[3], values[4], values[5], values[6]));
        }

        private static Submission? ReadSubmission(JsonElement? json)
        {
            if (json is not JsonElement root
                || root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("id", out var id) || id.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("status", out var status) || status.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("environment", out var environment) || environment.ValueKind != JsonValueKind.String)
            {
                return null;
            }
            return new Submission(id.GetString()!, status.GetString()!, environment.GetString()!);
        }

        private static AsyncResult? ReadAsyncResult(JsonElement? json)
        {
            if (json is not JsonElement root
                || root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("id", out var id) || id.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("status", out var status) || status.ValueKind != JsonValueKind.String)
            {
                return null;
            }

            switch (status.GetString())
            {
                case "pending":
                    return new AsyncResult(id.GetString()!, AsyncResultStatus.Pending);
                case "completed":
                    var result = root.TryGetProperty("result", out var scored) ? ReadResult(scored) : null;
                    return result is null ? null : new AsyncResult(id.GetString()!, AsyncResultStatus.Completed, result);
                case "failed":
                    var error = root.TryGetProperty("error", out var why) ? ReadResultError(why) : null;
                    return error is null ? null : new AsyncResult(id.GetString()!, AsyncResultStatus.Failed, error: error);
                default:
                    return null;
            }
        }

        // Why a text could not be scored, as a result or a webhook's delivery says it; null when it is not that.
        internal static ResultError? ReadResultError(JsonElement json) =>
            json.ValueKind == JsonValueKind.Object
            && json.TryGetProperty("code", out var code) && code.ValueKind == JsonValueKind.String
            && json.TryGetProperty("message", out var message) && message.ValueKind == JsonValueKind.String
                ? new ResultError(code.GetString()!, message.GetString()!)
                : null;

        private static PublishableKey? ReadPublishableKey(JsonElement? json)
        {
            if (json is not JsonElement root
                || root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("id", out var id) || id.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("publishable_key", out var key) || key.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("expires_at", out var expiresAt) || expiresAt.ValueKind != JsonValueKind.String)
            {
                return null;
            }

            // What the API left unset, or wrote in a form not expected here, is null.
            string? Text(string name) =>
                root.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
            var origins = root.TryGetProperty("allowed_origins", out var list) && list.ValueKind == JsonValueKind.Array
                ? list.EnumerateArray().Where(origin => origin.ValueKind == JsonValueKind.String).Select(origin => origin.GetString()!).ToList()
                : null;
            var maxUnits = root.TryGetProperty("max_units", out var units) && units.ValueKind == JsonValueKind.Number && units.TryGetInt64(out var whole)
                ? whole
                : (long?)null;
            return new PublishableKey(id.GetString()!, key.GetString()!, expiresAt.GetString()!, origins, Text("device_key"), maxUnits, Text("label"));
        }

        private static DetoxifyException Unexpected(int status, int? retryAfter) =>
            new DetoxifyException($"The API answered with an unexpected response (HTTP {status}).", "unexpected_response", status, retryAfter: retryAfter);

        /// <inheritdoc />
        public void Dispose()
        {
            if (_ownsHttp) _http.Dispose();
        }
    }
}

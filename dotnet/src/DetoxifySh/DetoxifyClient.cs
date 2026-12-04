using System;
using System.Collections.Generic;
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
        /// <see cref="AnalyzeSegmentsAsync"/> for each segment's own scores.
        /// </remarks>
        Task<AnalyzeResult> AnalyzeAsync(string text, CancellationToken cancellationToken = default);

        /// <summary>
        /// Scores a text segment by segment: one result for each segment it was sent in, in order.
        /// Always a list, of one result when the text fits in one request (or
        /// <see cref="DetoxifyOptions.SplitLongTexts"/> is off). Segments are sent one after another;
        /// the first error is thrown and nothing more is sent.
        /// </summary>
        Task<IReadOnlyList<AnalyzeResult>> AnalyzeSegmentsAsync(string text, CancellationToken cancellationToken = default);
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
    /// text again neither calls the API nor is charged. Errors are never kept.
    /// </remarks>
    public sealed class DetoxifyClient : IDetoxifyClient, IDisposable
    {
        /// <summary>This library's version, sent in its User-Agent: the one in the repository's VERSION.</summary>
        public const string Version = "1.0.1";

        /// <summary>The longest text the API takes in one request, in UTF-16 code units (a string's <c>Length</c>).</summary>
        public const int MaxTextLength = 20_000;

        // Codes that may succeed if the same call is made again.
        private static readonly HashSet<string> RetriedCodes = new HashSet<string>
        {
            "rate_limited", "overloaded", "auth_unavailable", "metering_unavailable", "analysis_failed", "analysis_timeout",
        };

        private static readonly string[] ScoreFields =
        {
            "toxicity", "severe_toxicity", "obscene", "threat", "insult", "identity_attack",
        };

        // The longest wait a Retry-After can ask for; a longer one is waited this long.
        private const int MaxRetryAfterSeconds = 60;

        private static readonly Random Jitter = new Random();

        private readonly HttpClient _http;
        private readonly bool _ownsHttp;
        private readonly string? _apiKey;
        private readonly Uri _endpoint;
        private readonly TimeSpan _timeout;
        private readonly int _maxRetries;
        private readonly bool _splitLongTexts;
        private readonly DetoxifyResultCache _cache;

        /// <summary>A client with its own connection pool. Dispose it when done, or keep one for the app's life.</summary>
        public DetoxifyClient(DetoxifyOptions? options = null)
            : this(new HttpClient { Timeout = System.Threading.Timeout.InfiniteTimeSpan }, options ?? new DetoxifyOptions(), null, ownsHttp: true)
        {
        }

        /// <summary>A client on an <see cref="HttpClient"/> of your own, which it does not dispose.</summary>
        public DetoxifyClient(HttpClient httpClient, DetoxifyOptions options)
            : this(httpClient, options, null, ownsHttp: false)
        {
        }

        /// <summary>A client of <c>IHttpClientFactory</c> with a cache of its own.</summary>
        public DetoxifyClient(HttpClient httpClient, IOptions<DetoxifyOptions> options)
            : this(httpClient, options.Value, null, ownsHttp: false)
        {
        }

        /// <summary>
        /// The constructor <c>AddDetoxify</c> uses, through <c>IHttpClientFactory</c>. The factory makes a
        /// client per use, so the cache is a singleton they share.
        /// </summary>
        [ActivatorUtilitiesConstructor]
        public DetoxifyClient(HttpClient httpClient, IOptions<DetoxifyOptions> options, DetoxifyResultCache cache)
            : this(httpClient, options.Value, cache ?? throw new ArgumentNullException(nameof(cache)), ownsHttp: false)
        {
        }

        private DetoxifyClient(HttpClient httpClient, DetoxifyOptions options, DetoxifyResultCache? cache, bool ownsHttp)
        {
            _http = httpClient ?? throw new ArgumentNullException(nameof(httpClient));
            _ownsHttp = ownsHttp;
            _apiKey = string.IsNullOrEmpty(options.ApiKey) ? null : options.ApiKey;
            _endpoint = new Uri(options.BaseUrl.TrimEnd('/') + "/v1/analyze");
            _timeout = options.Timeout;
            _maxRetries = options.MaxRetries;
            _splitLongTexts = options.SplitLongTexts;
            _cache = cache ?? new DetoxifyResultCache(options.Cache);
        }

        /// <summary>How to wait before a retry. Replaced in tests so that no real time passes.</summary>
        internal Func<TimeSpan, CancellationToken, Task> Delay { get; set; } = Task.Delay;

        /// <summary>The address calls go to.</summary>
        public Uri Endpoint => _endpoint;

        /// <inheritdoc />
        public override string ToString() => $"DetoxifyClient {{ Endpoint = {_endpoint} }}";

        /// <inheritdoc />
        public async Task<AnalyzeResult> AnalyzeAsync(string text, CancellationToken cancellationToken = default)
        {
            var results = await AnalyzeSegmentsAsync(text, cancellationToken).ConfigureAwait(false);
            var first = results[0];
            if (results.Count == 1) return first;

            // Results cannot be changed, so the cache's own are safe to hand out; this one is new.
            double Highest(Func<Scores, double> score) => results.Max(result => score(result.Scores));
            return new AnalyzeResult(first.Model, new Scores(
                Highest(scores => scores.Toxicity),
                Highest(scores => scores.SevereToxicity),
                Highest(scores => scores.Obscene),
                Highest(scores => scores.Threat),
                Highest(scores => scores.Insult),
                Highest(scores => scores.IdentityAttack)));
        }

        /// <inheritdoc />
        public async Task<IReadOnlyList<AnalyzeResult>> AnalyzeSegmentsAsync(string text, CancellationToken cancellationToken = default)
        {
            if (text is null) throw new ArgumentNullException(nameof(text));
            var segments = _splitLongTexts ? Segments.Of(text) : new[] { text };
            var results = new List<AnalyzeResult>(segments.Count);

            // One after another, never together: an error on one must stop the rest being sent (and charged).
            foreach (var segment in segments)
            {
                results.Add(await AnalyzeOneAsync(segment, cancellationToken).ConfigureAwait(false));
            }
            return results;
        }

        // One request's worth of text: from the cache, or from the API with retries.
        private async Task<AnalyzeResult> AnalyzeOneAsync(string text, CancellationToken cancellationToken)
        {
            if (_cache.Get(text) is { } cached) return cached;
            var body = JsonSerializer.Serialize(new Dictionary<string, string> { ["text"] = text });

            for (var retry = 0; ; retry++)
            {
                var (result, error, retried) = await AttemptAsync(body, cancellationToken).ConfigureAwait(false);
                if (result is not null)
                {
                    _cache.Set(text, result);
                    return result;
                }
                if (!retried || retry >= _maxRetries) throw error!;
                await Delay(WaitBefore(error!, retry), cancellationToken).ConfigureAwait(false);
            }
        }

        private async Task<(AnalyzeResult? Result, DetoxifyException? Error, bool Retry)> AttemptAsync(
            string body, CancellationToken cancellationToken)
        {
            using var attempt = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            attempt.CancelAfter(_timeout);
            using var request = new HttpRequestMessage(HttpMethod.Post, _endpoint)
            {
                Content = new StringContent(body, Encoding.UTF8, "application/json"),
            };
            request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            request.Headers.TryAddWithoutValidation("User-Agent", $"detoxify-sh-dotnet/{Version} (dotnet/{Environment.Version})");
            if (_apiKey is not null) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _apiKey);

            try
            {
                using var response = await _http.SendAsync(request, attempt.Token).ConfigureAwait(false);
                var content = await response.Content.ReadAsByteArrayAsync().ConfigureAwait(false);
                return Interpret((int)response.StatusCode, RetryAfterOf(response), content);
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
        internal static (AnalyzeResult? Result, DetoxifyException? Error, bool Retry) Interpret(int status, int? retryAfter, byte[] content)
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

            if (status == 200)
            {
                var result = ReadResult(json);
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
                    return new AuthenticationException(message, code, status, details, helpUrl, retryAfter);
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

        private static AnalyzeResult? ReadResult(JsonElement? json)
        {
            if (json is not JsonElement root
                || root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("model", out var model) || model.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("scores", out var scores) || scores.ValueKind != JsonValueKind.Object)
            {
                return null;
            }
            var values = new double[ScoreFields.Length];
            for (var i = 0; i < ScoreFields.Length; i++)
            {
                if (!scores.TryGetProperty(ScoreFields[i], out var value) || value.ValueKind != JsonValueKind.Number) return null;
                values[i] = value.GetDouble();
            }
            return new AnalyzeResult(model.GetString()!, new Scores(values[0], values[1], values[2], values[3], values[4], values[5]));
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

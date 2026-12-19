using System;
using System.Threading;
using System.Threading.Tasks;

namespace DetoxifySh
{
    /// <summary>
    /// Where a client runs, which decides the kind of key it will use.
    /// </summary>
    public enum DetoxifyMode
    {
        /// <summary>On your server, with your API key.</summary>
        Server = 0,

        /// <summary>
        /// On a person's device (a MAUI, desktop or Blazor WebAssembly app), where an API key must
        /// never be, with a publishable key your server minted.
        /// </summary>
        Client = 1,
    }

    /// <summary>Settings for a <see cref="DetoxifyClient"/>. Bind them from configuration with <c>AddDetoxify</c>.</summary>
    public sealed class DetoxifyOptions
    {
        /// <summary>The API's production address.</summary>
        public const string DefaultBaseUrl = "https://api.detoxify.sh";

        private string? _apiKey;
        private bool _apiKeySet;

        /// <summary>
        /// <see cref="DetoxifyMode.Server"/> or <see cref="DetoxifyMode.Client"/>. Left unset (null),
        /// it is <c>Client</c> when a <see cref="PublishableKey"/>, a
        /// <see cref="PublishableKeyProvider"/> or a <see cref="DeviceKey"/> is given, and
        /// <c>Server</c> otherwise. In client mode the client refuses an API key instead of using
        /// one where it could be read, and calls with a publishable key. Set it to say otherwise:
        /// <c>Client</c> for an app that calls with no key at all, or <c>Server</c> to have a
        /// publishable key that strayed onto a server refused.
        /// </summary>
        public DetoxifyMode? Mode { get; set; }

        /// <summary>The mode these settings mean: the one set, else client mode exactly when a publishable key, a way to fetch one or a device key is given.</summary>
        internal DetoxifyMode ResolvedMode =>
            Mode ?? (!string.IsNullOrEmpty(PublishableKey) || PublishableKeyProvider is not null || DeviceKey is not null
                ? DetoxifyMode.Client
                : DetoxifyMode.Server);

        /// <summary>
        /// Server mode. Your API key (<c>dtx_…</c>). Until it is set it is the
        /// <c>DETOXIFY_API_KEY</c> environment variable; set it to null to call without a key, with
        /// the small anonymous allowance. In client mode the environment is never read, and a key
        /// set here is refused.
        /// </summary>
        public string? ApiKey
        {
            // The environment is read here and not when the options are made, so that choosing
            // client mode afterwards (by name, or by giving a publishable key) means the variable
            // is never looked at.
            get => _apiKeySet ? _apiKey : ResolvedMode == DetoxifyMode.Client ? null : Environment.GetEnvironmentVariable("DETOXIFY_API_KEY");
            set
            {
                _apiKey = value;
                _apiKeySet = true;
            }
        }

        /// <summary>
        /// Client mode. A publishable key (<c>dtxp_…</c>) your server minted. Alone, it cannot be
        /// replaced when it expires; with a <see cref="PublishableKeyProvider"/> too, it is the key
        /// used first. With neither, calls are anonymous.
        /// </summary>
        public string? PublishableKey { get; set; }

        /// <summary>
        /// Client mode. How to get a publishable key: usually a request to a route on your own
        /// server that calls <see cref="IDetoxifyClient.CreatePublishableKeyAsync"/>. Called before
        /// the first request that needs a key, and again when the API says the key has expired.
        /// Calls made together share one fetch.
        /// </summary>
        public Func<CancellationToken, Task<string>>? PublishableKeyProvider { get; set; }

        /// <summary>
        /// Client mode. The device key the publishable key is locked to; each request is then
        /// signed with it. The client does not dispose it.
        /// </summary>
        public DeviceKey? DeviceKey { get; set; }

        /// <summary>
        /// The model to score with, for every call that does not name one itself: <c>textdetox</c>,
        /// say, which reads many languages, returns only <see cref="Scores.Toxicity"/>, needs a paid
        /// plan and costs more units. Default null: none, which is the API's default model (<c>detoxify</c>).
        /// </summary>
        public string? Model { get; set; }

        /// <summary>Defaults to <see cref="DefaultBaseUrl"/>.</summary>
        public string BaseUrl { get; set; } = DefaultBaseUrl;

        /// <summary>How long one attempt may take. Default 30 seconds.</summary>
        public TimeSpan Timeout { get; set; } = TimeSpan.FromSeconds(30);

        /// <summary>How many times to retry a call that may succeed if retried. Default 2.</summary>
        public int MaxRetries { get; set; } = 2;

        /// <summary>
        /// How many results to keep in memory, and for how long: analyzing the same text again then
        /// neither calls the API nor is charged. Default 1000 results, each kept six hours; null keeps none.
        /// </summary>
        public DetoxifyCacheOptions? Cache { get; set; } = new DetoxifyCacheOptions();

        /// <summary>
        /// Somewhere to keep results that processes can share, such as Redis or a database table
        /// (<see cref="DetoxifyRedisStore"/>, <see cref="DetoxifySqlStore"/>, or a store of your own).
        /// Given one, the client keeps results there and not in memory. A store that fails or is
        /// slow never fails a call. With <c>AddDetoxify</c>, a registered
        /// <see cref="IDetoxifyCacheStore"/> service is used when this is null.
        /// </summary>
        public IDetoxifyCacheStore? CacheStore { get; set; }

        /// <summary>
        /// How long one read or write of a <see cref="CacheStore"/> may take. Default 250 ms. Past
        /// it a read counts as a miss and a write is dropped.
        /// </summary>
        public TimeSpan CacheTimeout { get; set; } = TimeSpan.FromMilliseconds(250);

        /// <summary>Told when a <see cref="CacheStore"/> fails or is too slow. Nothing is logged otherwise.</summary>
        public Action<Exception, DetoxifyCacheOperation>? OnCacheError { get; set; }

        /// <summary>
        /// Sends a text longer than the model takes in one request (<see cref="DetoxifyClient.MaxTextLengths"/>)
        /// as several, cut between sentences where it can be. Default true. Each segment is a request of
        /// its own, and is charged as one. With false a long text is sent whole and the API refuses it
        /// (<see cref="InvalidRequestException"/>).
        /// </summary>
        public bool SplitLongTexts { get; set; } = true;

        /// <inheritdoc />
        public override string ToString() => $"DetoxifyOptions {{ BaseUrl = {BaseUrl} }}";
    }
}

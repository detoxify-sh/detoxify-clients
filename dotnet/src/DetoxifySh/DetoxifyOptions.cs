using System;

namespace DetoxifySh
{
    /// <summary>Settings for a <see cref="DetoxifyClient"/>. Bind them from configuration with <c>AddDetoxify</c>.</summary>
    public sealed class DetoxifyOptions
    {
        /// <summary>The API's production address.</summary>
        public const string DefaultBaseUrl = "https://api.detoxify.sh";

        /// <summary>
        /// Your API key (<c>dtx_…</c>). Starts as the <c>DETOXIFY_API_KEY</c> environment variable;
        /// set it to null to call without a key, with the small anonymous allowance.
        /// </summary>
        public string? ApiKey { get; set; } = Environment.GetEnvironmentVariable("DETOXIFY_API_KEY");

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
        /// Sends a text longer than the API takes in one request (<see cref="DetoxifyClient.MaxTextLength"/>)
        /// as several, cut between sentences where it can be. Default true. Each segment is a request of
        /// its own, and is charged as one. With false a long text is sent whole and the API refuses it
        /// (<see cref="InvalidRequestException"/>).
        /// </summary>
        public bool SplitLongTexts { get; set; } = true;

        /// <inheritdoc />
        public override string ToString() => $"DetoxifyOptions {{ BaseUrl = {BaseUrl} }}";
    }
}

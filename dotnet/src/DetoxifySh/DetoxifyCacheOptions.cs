using System;

namespace DetoxifySh
{
    /// <summary>
    /// How a <see cref="DetoxifyClient"/> keeps the results of recent calls. Bound from configuration as
    /// <c>Cache:MaxSize</c> and <c>Cache:MaxAge</c> (as <c>06:00:00</c>).
    /// </summary>
    public sealed class DetoxifyCacheOptions
    {
        /// <summary>How many results a client keeps by default.</summary>
        public const int DefaultMaxSize = 1000;

        /// <summary>How long a client keeps a result by default: six hours.</summary>
        public static readonly TimeSpan DefaultMaxAge = TimeSpan.FromHours(6);

        /// <summary>
        /// How many results to keep; the least recently used goes first. Default 1000; 0 keeps none.
        /// </summary>
        public int MaxSize { get; set; } = DefaultMaxSize;

        /// <summary>
        /// How long a result is kept after it was fetched, however often it is read. Default six hours;
        /// null keeps it until it is pushed out.
        /// </summary>
        public TimeSpan? MaxAge { get; set; } = DefaultMaxAge;

        /// <inheritdoc />
        public override string ToString() => $"DetoxifyCacheOptions {{ MaxSize = {MaxSize}, MaxAge = {MaxAge} }}";
    }
}

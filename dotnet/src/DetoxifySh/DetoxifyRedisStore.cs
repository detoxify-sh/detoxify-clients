using System;
using System.Threading;
using System.Threading.Tasks;

namespace DetoxifySh
{
    /// <summary>
    /// Keeps results in Redis, or anything that speaks its protocol (Valkey, KeyDB, Dragonfly),
    /// through a client you have already connected. This package depends on no Redis client, so
    /// you give it the two calls. With StackExchange.Redis:
    /// </summary>
    /// <example>
    /// <code>
    /// var db = redis.GetDatabase();
    /// var store = new DetoxifyRedisStore(
    ///     async key => await db.StringGetAsync(key),
    ///     (key, value, timeToLive) => db.StringSetAsync(key, value, timeToLive));
    /// </code>
    /// </example>
    public sealed class DetoxifyRedisStore : IDetoxifyCacheStore
    {
        private readonly Func<string, Task<string?>> _get;
        private readonly Func<string, string, TimeSpan, Task> _set;
        private readonly TimeSpan? _timeToLive;

        /// <param name="get"><c>GET key</c>: the string, or null when there is none.</param>
        /// <param name="set"><c>SET key value EX seconds</c>.</param>
        /// <param name="timeToLive">How long a result is kept, in place of the client's six hours. Whole seconds, rounded up.</param>
        /// <exception cref="ArgumentOutOfRangeException">If <paramref name="timeToLive"/> is under a second.</exception>
        public DetoxifyRedisStore(Func<string, Task<string?>> get, Func<string, string, TimeSpan, Task> set, TimeSpan? timeToLive = null)
        {
            _get = get ?? throw new ArgumentNullException(nameof(get));
            _set = set ?? throw new ArgumentNullException(nameof(set));
            _timeToLive = CacheCodec.Seconds(timeToLive) is long seconds ? TimeSpan.FromSeconds(seconds) : (TimeSpan?)null;
        }

        /// <inheritdoc />
        public ValueTask<string?> GetAsync(string key, CancellationToken cancellationToken) =>
            new ValueTask<string?>(_get(key));

        /// <inheritdoc />
        public ValueTask SetAsync(string key, string value, TimeSpan timeToLive, CancellationToken cancellationToken) =>
            new ValueTask(_set(key, value, _timeToLive ?? timeToLive));
    }
}

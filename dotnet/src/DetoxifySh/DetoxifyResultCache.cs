using System;

namespace DetoxifySh
{
    /// <summary>
    /// The results a <see cref="DetoxifyClient"/> keeps in memory. <c>AddDetoxify</c> registers one as a
    /// singleton, so every client it makes shares it; a client made with <c>new</c> makes its own.
    /// </summary>
    public sealed class DetoxifyResultCache
    {
        private readonly LruCache<string, AnalyzeResult>? _entries;

        /// <summary>A cache with these settings; null, or a <c>MaxSize</c> of 0, keeps nothing.</summary>
        /// <exception cref="ArgumentOutOfRangeException">If <c>MaxSize</c> is negative or <c>MaxAge</c> is not positive.</exception>
        public DetoxifyResultCache(DetoxifyCacheOptions? options)
            : this(options, clock: null)
        {
        }

        internal DetoxifyResultCache(DetoxifyCacheOptions? options, Func<TimeSpan>? clock)
        {
            if (options is null) return;
            var entries = new LruCache<string, AnalyzeResult>(options, clock);
            _entries = options.MaxSize == 0 ? null : entries;
        }

        /// <summary>Forgets every result.</summary>
        public void Clear() => _entries?.Clear();

        internal AnalyzeResult? Get(string text) => _entries?.Get(text);

        internal void Set(string text, AnalyzeResult result) => _entries?.Set(text, result);
    }
}

using System;
using System.Globalization;

namespace DetoxifySh
{
    /// <summary>
    /// The results a <see cref="DetoxifyClient"/> keeps: in memory, or in a store
    /// (<see cref="IDetoxifyCacheStore"/>) when it is given one. <c>AddDetoxify</c> registers one as a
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

        /// <summary>A cache that keeps results in a store, and none in memory.</summary>
        public DetoxifyResultCache(IDetoxifyCacheStore store)
            : this(null, store ?? throw new ArgumentNullException(nameof(store)))
        {
        }

        internal DetoxifyResultCache(DetoxifyCacheOptions? options, IDetoxifyCacheStore? store)
            : this(options, clock: null)
        {
            Store = store;
            // A store replaces memory: results are kept there and not here.
            if (store is not null) _entries = null;
        }

        internal DetoxifyResultCache(DetoxifyCacheOptions? options, Func<TimeSpan>? clock)
        {
            if (options is null) return;
            var entries = new LruCache<string, AnalyzeResult>(options, clock);
            _entries = options.MaxSize == 0 ? null : entries;
        }

        /// <summary>Where results are kept in place of memory, if anywhere.</summary>
        internal IDetoxifyCacheStore? Store { get; }

        /// <summary>Forgets every result kept in memory. A store's are left alone.</summary>
        public void Clear() => _entries?.Clear();

        internal AnalyzeResult? Get(string text, string? model) => _entries?.Get(KeyOf(text, model));

        internal void Set(string text, string? model, AnalyzeResult result) => _entries?.Set(KeyOf(text, model), result);

        // One model's result for a text is never another's, and no model is the default model
        // named. The model's length comes first so that no text can be mistaken for a model and
        // a text.
        private static string KeyOf(string text, string? model)
        {
            var named = model ?? DetoxifyClient.DefaultModel;
            return named.Length.ToString(CultureInfo.InvariantCulture) + ":" + named + text;
        }
    }
}

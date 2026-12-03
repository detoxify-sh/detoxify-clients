using System;
using System.Collections.Generic;
using System.Diagnostics;

namespace DetoxifySh
{
    /// <summary>
    /// A least-recently-used cache with an optional time to live: a dictionary for lookups and a linked
    /// list in order of use, the least recently used first.
    /// </summary>
    /// <remarks>
    /// Reading an entry makes it recently used but does not extend its life: its age is measured from
    /// when it was stored, so a result read constantly is still refetched after <c>MaxAge</c> (and a
    /// change of model on the server is picked up). Safe to share between threads.
    /// </remarks>
    internal sealed class LruCache<TKey, TValue>
        where TKey : notnull
        where TValue : class
    {
        private sealed class Entry
        {
            public Entry(TKey key, TValue value, TimeSpan storedAt)
            {
                Key = key;
                Value = value;
                StoredAt = storedAt;
            }

            public TKey Key { get; }
            public TValue Value { get; }
            public TimeSpan StoredAt { get; }
        }

        /// <summary>A monotonic clock. Stopwatch ticks are not TimeSpan ticks, hence the division.</summary>
        internal static readonly Func<TimeSpan> Monotonic =
            () => TimeSpan.FromSeconds((double)Stopwatch.GetTimestamp() / Stopwatch.Frequency);

        private readonly int _maxSize;
        private readonly TimeSpan? _maxAge;
        private readonly Func<TimeSpan> _clock;
        private readonly Dictionary<TKey, LinkedListNode<Entry>> _index = new Dictionary<TKey, LinkedListNode<Entry>>();
        private readonly LinkedList<Entry> _order = new LinkedList<Entry>();
        private readonly object _lock = new object();

        public LruCache(DetoxifyCacheOptions options, Func<TimeSpan>? clock = null)
        {
            if (options.MaxSize < 0)
            {
                throw new ArgumentOutOfRangeException(nameof(options), options.MaxSize, "The cache's MaxSize must be 0 or more.");
            }
            if (options.MaxAge is { } age && age <= TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(nameof(options), age, "The cache's MaxAge must be more than zero, or null.");
            }
            _maxSize = options.MaxSize;
            _maxAge = options.MaxAge;
            _clock = clock ?? Monotonic;
        }

        public int Count
        {
            get { lock (_lock) return _index.Count; }
        }

        public TValue? Get(TKey key)
        {
            lock (_lock)
            {
                if (!_index.TryGetValue(key, out var node)) return null;
                if (_maxAge is { } age && _clock() - node.Value.StoredAt >= age)
                {
                    Remove(node);
                    return null;
                }
                _order.Remove(node);
                _order.AddLast(node);
                return node.Value.Value;
            }
        }

        public void Set(TKey key, TValue value)
        {
            if (_maxSize == 0) return;
            lock (_lock)
            {
                if (_index.TryGetValue(key, out var existing)) Remove(existing);
                else if (_index.Count >= _maxSize && _order.First is { } oldest) Remove(oldest);
                _index[key] = _order.AddLast(new Entry(key, value, _clock()));
            }
        }

        public void Clear()
        {
            lock (_lock)
            {
                _index.Clear();
                _order.Clear();
            }
        }

        private void Remove(LinkedListNode<Entry> node)
        {
            _order.Remove(node);
            _index.Remove(node.Value.Key);
        }
    }
}

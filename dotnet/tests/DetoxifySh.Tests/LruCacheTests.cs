using Xunit;

namespace DetoxifySh.Tests;

public sealed class LruCacheTests
{
    private TimeSpan _now = TimeSpan.Zero;

    private LruCache<string, string> Cache(int maxSize = 1000, TimeSpan? maxAge = null) =>
        new(new DetoxifyCacheOptions { MaxSize = maxSize, MaxAge = maxAge }, () => _now);

    [Fact]
    public void ReturnsWhatWasStoredAndNothingForAKeyItDoesNotHold()
    {
        var cache = Cache();
        cache.Set("a", "1");
        Assert.Equal("1", cache.Get("a"));
        Assert.Null(cache.Get("b"));
    }

    [Fact]
    public void DefaultsTo1000EntriesKeptSixHours()
    {
        var options = new DetoxifyOptions();
        Assert.NotNull(options.Cache);
        Assert.Equal(1000, options.Cache!.MaxSize);
        Assert.Equal(TimeSpan.FromHours(6), options.Cache.MaxAge);
    }

    [Fact]
    public void EvictsTheLeastRecentlyUsedWhereReadingAnEntryUsesIt()
    {
        var cache = Cache(maxSize: 2);
        cache.Set("a", "1");
        cache.Set("b", "2");
        cache.Get("a");
        cache.Set("c", "3");
        Assert.Null(cache.Get("b"));
        Assert.Equal("1", cache.Get("a"));
        Assert.Equal("3", cache.Get("c"));
        Assert.Equal(2, cache.Count);
    }

    [Fact]
    public void ExpiresAnEntryMaxAgeAfterItWasStoredHoweverOftenItIsRead()
    {
        var cache = Cache(maxAge: TimeSpan.FromSeconds(100));
        cache.Set("a", "1");
        _now = TimeSpan.FromSeconds(60);
        Assert.Equal("1", cache.Get("a"));
        _now = TimeSpan.FromSeconds(99);
        Assert.Equal("1", cache.Get("a"));
        _now = TimeSpan.FromSeconds(100);
        Assert.Null(cache.Get("a"));
        Assert.Equal(0, cache.Count);
    }

    [Fact]
    public void KeepsEntriesIndefinitelyWithNoMaxAge()
    {
        var cache = Cache(maxAge: null);
        cache.Set("a", "1");
        _now = TimeSpan.FromDays(365);
        Assert.Equal("1", cache.Get("a"));
    }

    [Fact]
    public void ReplacesAnEntryStoredAgainAndRestartsItsAge()
    {
        var cache = Cache(maxSize: 2, maxAge: TimeSpan.FromSeconds(100));
        cache.Set("a", "1");
        cache.Set("b", "2");
        _now = TimeSpan.FromSeconds(90);
        cache.Set("a", "10");
        Assert.Equal(2, cache.Count);
        _now = TimeSpan.FromSeconds(180);
        Assert.Equal("10", cache.Get("a"));
        Assert.Null(cache.Get("b"));
    }

    [Fact]
    public void KeepsNothingWithMaxSize0()
    {
        var cache = Cache(maxSize: 0);
        cache.Set("a", "1");
        Assert.Null(cache.Get("a"));
    }

    [Fact]
    public void Clears()
    {
        var cache = Cache();
        cache.Set("a", "1");
        cache.Clear();
        Assert.Null(cache.Get("a"));
    }

    [Fact]
    public void RefusesASizeOrAnAgeThatMakesNoSense()
    {
        Assert.Throws<ArgumentOutOfRangeException>(() => Cache(maxSize: -1));
        Assert.Throws<ArgumentOutOfRangeException>(() => Cache(maxAge: TimeSpan.Zero));
        Assert.Throws<ArgumentOutOfRangeException>(() => Cache(maxAge: TimeSpan.FromSeconds(-5)));
    }

    [Fact]
    public void TheRealClockMovesForward()
    {
        var before = LruCache<string, string>.Monotonic();
        Thread.Sleep(20);
        var elapsed = LruCache<string, string>.Monotonic() - before;
        Assert.InRange(elapsed, TimeSpan.FromMilliseconds(10), TimeSpan.FromSeconds(5));
    }

    [Fact]
    public async Task IsSafeToShareBetweenThreads()
    {
        var cache = new LruCache<string, string>(new DetoxifyCacheOptions { MaxSize = 50 });
        await Task.WhenAll(Enumerable.Range(0, 8).Select(offset => Task.Run(() =>
        {
            for (var i = 0; i < 2000; i++)
            {
                cache.Set(((offset + i) % 200).ToString(), i.ToString());
                cache.Get(((offset * 7 + i) % 200).ToString());
            }
        })));
        Assert.Equal(50, cache.Count);
    }
}

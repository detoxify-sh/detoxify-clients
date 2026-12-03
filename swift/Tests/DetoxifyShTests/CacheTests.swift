import Testing

@testable import DetoxifySh

@Suite struct LRUCacheTests {
    @Test func evictsTheLeastRecentlyUsed() {
        var cache = LRUCache<String, Int>(maxSize: 2, maxAge: nil)
        cache.set(1, for: "a", now: .zero)
        cache.set(2, for: "b", now: .zero)
        #expect(cache.value(for: "a", now: .zero) == 1)  // "b" is now the oldest
        cache.set(3, for: "c", now: .zero)
        #expect(cache.keys == ["a", "c"])
        #expect(cache.value(for: "b", now: .zero) == nil)
    }

    @Test func replacingAKeyMakesItTheNewest() {
        var cache = LRUCache<String, Int>(maxSize: 2, maxAge: nil)
        cache.set(1, for: "a", now: .zero)
        cache.set(2, for: "b", now: .zero)
        cache.set(10, for: "a", now: .zero)
        cache.set(3, for: "c", now: .zero)
        #expect(cache.keys == ["a", "c"])
        #expect(cache.value(for: "a", now: .zero) == 10)
    }

    @Test func agesFromWhenStoredNotWhenRead() {
        var cache = LRUCache<String, Int>(maxSize: 10, maxAge: .seconds(10))
        cache.set(1, for: "a", now: .zero)
        #expect(cache.value(for: "a", now: .seconds(9)) == 1)
        #expect(cache.value(for: "a", now: .seconds(10)) == nil)
        #expect(cache.count == 0)
    }

    @Test func keepsForeverWithNoMaxAge() {
        var cache = LRUCache<String, Int>(maxSize: 10, maxAge: nil)
        cache.set(1, for: "a", now: .zero)
        #expect(cache.value(for: "a", now: .seconds(1_000_000)) == 1)
    }

    @Test func keepsNothingAtSizeZero() {
        var cache = LRUCache<String, Int>(maxSize: 0, maxAge: nil)
        cache.set(1, for: "a", now: .zero)
        #expect(cache.count == 0)
    }

    @Test func keepsTheOrderThroughManyChanges() {
        var cache = LRUCache<Int, Int>(maxSize: 3, maxAge: nil)
        for key in 0..<10 { cache.set(key, for: key, now: .zero) }
        _ = cache.value(for: 7, now: .zero)
        cache.removeAll()
        #expect(cache.keys.isEmpty)
        for key in 0..<5 { cache.set(key, for: key, now: .zero) }
        _ = cache.value(for: 2, now: .zero)
        #expect(cache.keys == [3, 4, 2])
    }

    @Test func defaultsToAThousandForSixHours() {
        #expect(CacheOptions.default == CacheOptions(maxSize: 1000, maxAge: .seconds(21_600)))
    }
}

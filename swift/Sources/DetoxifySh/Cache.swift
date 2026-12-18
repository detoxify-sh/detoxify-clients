import Foundation

/// How a `DetoxifyClient` keeps the results of recent calls, so analyzing the same text again
/// neither calls the API nor is charged. Pass `nil` as the client's `cache` to turn it off.
public struct CacheOptions: Sendable, Hashable {
    /// The default: 1,000 results, each kept six hours.
    public static let `default` = CacheOptions()

    /// How many results to keep; the least recently used goes first. 0 keeps none.
    public var maxSize: Int
    /// How long a result is kept after it was fetched, however often it is read. `nil` keeps
    /// it until it is pushed out.
    public var maxAge: Duration?

    /// `maxSize` must be 0 or more, and `maxAge` more than zero.
    public init(maxSize: Int = 1000, maxAge: Duration? = .seconds(6 * 60 * 60)) {
        precondition(maxSize >= 0, "CacheOptions.maxSize must be 0 or more.")
        precondition(
            maxAge.map { $0 > .zero } ?? true, "CacheOptions.maxAge must be more than zero, or nil."
        )
        self.maxSize = maxSize
        self.maxAge = maxAge
    }
}

/// A least-recently-used map with an optional time to live: a dictionary for lookup and a
/// doubly linked list, threaded through the entries by key, for the order of use.
///
/// Reading an entry makes it recently used but does not extend its life: age is measured from
/// when it was stored, so a result read constantly is still refetched after `maxAge` (and a
/// change of model on the server is picked up).
struct LRUCache<Key: Hashable, Value> {
    private struct Entry {
        var value: Value
        var storedAt: Duration
        var older: Key?
        var newer: Key?
    }

    let maxSize: Int
    let maxAge: Duration?
    private var entries: [Key: Entry] = [:]
    private var oldest: Key?
    private var newest: Key?

    init(maxSize: Int, maxAge: Duration?) {
        self.maxSize = maxSize
        self.maxAge = maxAge
    }

    var count: Int { entries.count }

    /// Keys from least to most recently used.
    var keys: [Key] {
        var keys: [Key] = []
        var cursor = oldest
        while let key = cursor {
            keys.append(key)
            cursor = entries[key]?.newer
        }
        return keys
    }

    mutating func value(for key: Key, now: Duration) -> Value? {
        guard let entry = entries[key] else { return nil }
        if let maxAge, now - entry.storedAt >= maxAge {
            remove(key)
            return nil
        }
        unlink(key)
        link(key)
        return entry.value
    }

    mutating func set(_ value: Value, for key: Key, now: Duration) {
        guard maxSize > 0 else { return }
        remove(key)
        if entries.count >= maxSize, let oldest {
            remove(oldest)
        }
        entries[key] = Entry(value: value, storedAt: now)
        link(key)
    }

    mutating func removeAll() {
        entries.removeAll()
        oldest = nil
        newest = nil
    }

    private mutating func remove(_ key: Key) {
        guard entries[key] != nil else { return }
        unlink(key)
        entries[key] = nil
    }

    /// Makes `key`, which must be in `entries`, the newest.
    private mutating func link(_ key: Key) {
        entries[key]?.older = newest
        entries[key]?.newer = nil
        if let newest { entries[newest]?.newer = key } else { oldest = key }
        newest = key
    }

    private mutating func unlink(_ key: Key) {
        guard let entry = entries[key] else { return }
        if let older = entry.older {
            entries[older]?.newer = entry.newer
        } else {
            oldest = entry.newer
        }
        if let newer = entry.newer {
            entries[newer]?.older = entry.older
        } else {
            newest = entry.older
        }
    }
}

/// The client's results, shared safely by every task using one client.
actor ResultCache {
    private var lru: LRUCache<Data, AnalyzeResult>
    private let now: @Sendable () -> Duration

    init(_ options: CacheOptions, now: @escaping @Sendable () -> Duration) {
        lru = LRUCache(maxSize: options.maxSize, maxAge: options.maxAge)
        self.now = now
    }

    // Keyed by the text's UTF-8 bytes, not the String: Swift compares strings by canonical
    // equivalence, so "é" and "e\u{301}" are equal Strings, but they are different texts to
    // the API and may score differently.
    func result(for text: String, model: String?) -> AnalyzeResult? {
        lru.value(for: Self.key(text, model), now: now())
    }

    func store(_ result: AnalyzeResult, for text: String, model: String?) {
        lru.set(result, for: Self.key(text, model), now: now())
    }

    /// One model's result for a text is never another's; no model named is the default model,
    /// as it is to the API. The model's length comes first so that no text can be mistaken
    /// for a model and a text.
    static func key(_ text: String, _ model: String?) -> Data {
        let model = model ?? DetoxifyClient.defaultModel
        return Data("\(model.utf8.count):\(model)".utf8) + Data(text.utf8)
    }

    var count: Int { lru.count }
}

/// A monotonic clock, so a change to the wall clock neither expires nor revives a result.
let monotonicNow: @Sendable () -> Duration = {
    let origin = ContinuousClock.now
    return { ContinuousClock.now - origin }
}()

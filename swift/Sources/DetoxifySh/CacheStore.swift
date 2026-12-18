import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Somewhere to keep results other than this process's memory: Redis, a database table, a
/// folder of files, anything that can keep a string under a key for a while. Give one as a
/// client's `cache` and everything that shares it shares the results.
///
/// A store never fails a call: a `get` that throws or is slow is a miss, and a `set` that
/// throws or is slow is dropped (see `cacheTimeout` and `onCacheError`).
///
/// ```swift
/// struct MyStore: CacheStore {
///     func get(_ key: String) async throws -> String? { try await memcached.get(key) }
///     func set(_ key: String, value: String, ttlSeconds: Int) async throws {
///         try await memcached.set(key, value, expiresIn: ttlSeconds)
///     }
/// }
///
/// let detoxify = DetoxifyClient(cache: MyStore())
/// ```
public protocol CacheStore: Sendable {
    /// The string kept under `key`, or nil when there is none.
    func get(_ key: String) async throws -> String?
    /// Keeps `value` under `key` for `ttlSeconds`.
    func set(_ key: String, value: String, ttlSeconds: Int) async throws
}

/// Which operation of a store failed.
public enum CacheOperation: String, Sendable, Hashable {
    case get
    case set
}

/// Hears of each read or write of a store that threw or took too long. It cannot throw, so
/// it cannot fail the call either.
public typealias CacheErrorHandler =
    @Sendable (_ error: any Error, _ operation: CacheOperation) -> Void

/// What a `CacheErrorHandler` is given when a store did not answer within `cacheTimeout`.
public struct CacheTimeoutError: Error, Sendable, Hashable, CustomStringConvertible {
    public let operation: CacheOperation
    public let timeout: Duration

    public var description: String {
        "The cache store's \(operation.rawValue) took longer than \(timeout)."
    }
}

extension DetoxifyClient {
    /// What every key in a store starts with, for a request that names no model. The version
    /// is in it, so a later format never reads as this one.
    public static let cacheKeyPrefix = "detoxify:v1:"
    /// What a key starts with for a request that names a model.
    public static let modelCacheKeyPrefix = "detoxify:v3:"
    /// How long a result is kept in a store, in seconds: six hours from when it was fetched.
    public static let cacheTTLSeconds = 6 * 60 * 60
    /// How long one read or write of a store may take, unless the client is told otherwise.
    public static let defaultCacheTimeout = Duration.milliseconds(250)

    /// The key a result is kept under: a hash of the address, the model if one is named, and
    /// the text, never the text itself, so a store holds nothing a person wrote. The same in
    /// every Detoxify client, so clients in different languages share one store.
    public static func cacheKey(baseURL: URL, text: String, model: String? = nil) -> String {
        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        // With no model named the key is what it was before there were models to name, so
        // results kept then are still found. A named model has a prefix and a hash of its own.
        let hashed = model.map { "\(base)\n\($0)\n\(text)" } ?? "\(base)\n\(text)"
        return (model == nil ? cacheKeyPrefix : modelCacheKeyPrefix)
            + sha256(Data(hashed.utf8)).map { byte in
                let hex = String(byte, radix: 16)
                return hex.count == 1 ? "0" + hex : hex
            }.joined()
    }

    /// A result as a store keeps it: the API's own JSON, and nothing else.
    static func encodeCached(_ result: AnalyzeResult) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        func json(_ value: some Encodable) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        // Written by hand, because an encoder has no say in the order of an object's keys:
        // the scores the result has, in the API's order.
        let scores = try result.scores.inOrder.compactMap { name, score in
            try score.map { "\(try json(name)):\(try json($0))" }
        }
        return "{\"model\":\(try json(result.model)),\"scores\":{\(scores.joined(separator: ","))}}"
    }

    /// What a store answered, as a result, read as a response from the API is; nil for
    /// anything that is not one.
    static func decodeCached(_ value: String) -> AnalyzeResult? {
        try? JSONDecoder().decode(AnalyzeResult.self, from: Data(value.utf8))
    }

    /// One read or write of a store, which may throw, be slow or never answer. None of those
    /// may fail the call it is part of: each is reported and answers nil.
    static func storeCall<T: Sendable>(
        _ operation: CacheOperation,
        timeout: Duration,
        onError: CacheErrorHandler?,
        _ call: @escaping @Sendable () async throws -> T
    ) async -> T? {
        // Two tasks of their own and whichever answers first, not a task group: a group waits
        // for every child before it returns, so a store that ignores cancellation would hold
        // the call for as long as it liked. Left behind, such a store's task ends when the
        // store does.
        let (answers, answer) = AsyncStream.makeStream(
            of: Result<T, any Error>.self, bufferingPolicy: .bufferingOldest(1))
        let work = Task {
            do { answer.yield(.success(try await call())) } catch { answer.yield(.failure(error)) }
        }
        let timer = Task {
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            answer.yield(.failure(CacheTimeoutError(operation: operation, timeout: timeout)))
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        var iterator = answers.makeAsyncIterator()
        switch await iterator.next() {
        case .success(let value):
            return value
        case .failure(let error):
            onError?(error, operation)
            return nil
        case nil:
            // The calling task was cancelled, which is not the store's failure.
            return nil
        }
    }

    // MARK: - Clients that keep their results in a store

    // Each initializer again, taking a store where the other takes `CacheOptions`: one
    // `cache` argument, and the two settings that only a store has beside it.

    /// A client given no key, which keeps its results in a store and not in memory.
    ///
    /// - Parameters:
    ///   - cache: Where results are kept (see `CacheStore`).
    ///   - cacheTimeout: How long one read or write of the store may take. Default 250
    ///     milliseconds. A read over it is a miss; a write over it is dropped.
    ///   - onCacheError: Hears of each read or write that threw or took too long.
    ///
    /// The other parameters are as in the initializer without a key.
    public convenience init(
        mode: Mode = .platformDefault,
        model: String? = nil,
        baseURL: URL = DetoxifyClient.defaultBaseURL,
        timeout: Duration = .seconds(30),
        maxRetries: Int = 2,
        cache: any CacheStore,
        cacheTimeout: Duration = DetoxifyClient.defaultCacheTimeout,
        onCacheError: CacheErrorHandler? = nil,
        splitLongTexts: Bool = true,
        session: URLSession = .shared
    ) {
        self.init(
            mode: mode, apiKey: .environment, model: model, baseURL: baseURL, timeout: timeout,
            maxRetries: maxRetries, cache: nil, store: cache, cacheTimeout: cacheTimeout,
            onCacheError: onCacheError, splitLongTexts: splitLongTexts, session: session,
            sleep: { try await Task.sleep(for: $0) }, now: monotonicNow)
    }

    /// A client for your server, with the API key you give it, which keeps its results in a
    /// store and not in memory. `cache`, `cacheTimeout` and `onCacheError` are as above; the
    /// rest as in the initializer that takes an API key.
    public convenience init(
        mode: Mode = .platformDefault,
        apiKey: String?,
        model: String? = nil,
        baseURL: URL = DetoxifyClient.defaultBaseURL,
        timeout: Duration = .seconds(30),
        maxRetries: Int = 2,
        cache: any CacheStore,
        cacheTimeout: Duration = DetoxifyClient.defaultCacheTimeout,
        onCacheError: CacheErrorHandler? = nil,
        splitLongTexts: Bool = true,
        session: URLSession = .shared
    ) {
        self.init(
            mode: mode, apiKey: .given(apiKey), model: model, baseURL: baseURL, timeout: timeout,
            maxRetries: maxRetries, cache: nil, store: cache, cacheTimeout: cacheTimeout,
            onCacheError: onCacheError, splitLongTexts: splitLongTexts, session: session,
            sleep: { try await Task.sleep(for: $0) }, now: monotonicNow)
    }

    /// A client for an app, with a publishable key, which keeps its results in a store and
    /// not in memory. `cache`, `cacheTimeout` and `onCacheError` are as above; the rest as in
    /// the initializer that takes a publishable key as a string.
    public convenience init(
        mode: Mode = .client,
        publishableKey: String,
        deviceKey: DeviceKey? = nil,
        model: String? = nil,
        baseURL: URL = DetoxifyClient.defaultBaseURL,
        timeout: Duration = .seconds(30),
        maxRetries: Int = 2,
        cache: any CacheStore,
        cacheTimeout: Duration = DetoxifyClient.defaultCacheTimeout,
        onCacheError: CacheErrorHandler? = nil,
        splitLongTexts: Bool = true,
        session: URLSession = .shared
    ) {
        self.init(
            mode: mode, apiKey: .environment, publishableKey: publishableKey,
            deviceKey: deviceKey, model: model, baseURL: baseURL, timeout: timeout,
            maxRetries: maxRetries,
            cache: nil, store: cache, cacheTimeout: cacheTimeout, onCacheError: onCacheError,
            splitLongTexts: splitLongTexts, session: session,
            sleep: { try await Task.sleep(for: $0) }, now: monotonicNow)
    }

    /// A client for an app, which fetches its publishable keys itself and keeps its results
    /// in a store and not in memory. `cache`, `cacheTimeout` and `onCacheError` are as above;
    /// the rest as in the initializer that takes a function.
    public convenience init(
        mode: Mode = .client,
        publishableKey: @escaping PublishableKeyProvider,
        deviceKey: DeviceKey? = nil,
        model: String? = nil,
        baseURL: URL = DetoxifyClient.defaultBaseURL,
        timeout: Duration = .seconds(30),
        maxRetries: Int = 2,
        cache: any CacheStore,
        cacheTimeout: Duration = DetoxifyClient.defaultCacheTimeout,
        onCacheError: CacheErrorHandler? = nil,
        splitLongTexts: Bool = true,
        session: URLSession = .shared
    ) {
        self.init(
            mode: mode, apiKey: .environment, publishableKeyProvider: publishableKey,
            deviceKey: deviceKey, model: model, baseURL: baseURL, timeout: timeout,
            maxRetries: maxRetries,
            cache: nil, store: cache, cacheTimeout: cacheTimeout, onCacheError: onCacheError,
            splitLongTexts: splitLongTexts, session: session,
            sleep: { try await Task.sleep(for: $0) }, now: monotonicNow)
    }

    #if canImport(CryptoKit)
        /// A client for an app, which fetches publishable keys locked to this device and
        /// keeps its results in a store and not in memory. `cache`, `cacheTimeout` and
        /// `onCacheError` are as above; the rest as in the initializer whose function takes
        /// the device key.
        public convenience init(
            mode: Mode = .client,
            publishableKey: @escaping DevicePublishableKeyProvider,
            deviceKey: DeviceKey? = nil,
            model: String? = nil,
            baseURL: URL = DetoxifyClient.defaultBaseURL,
            timeout: Duration = .seconds(30),
            maxRetries: Int = 2,
            cache: any CacheStore,
            cacheTimeout: Duration = DetoxifyClient.defaultCacheTimeout,
            onCacheError: CacheErrorHandler? = nil,
            splitLongTexts: Bool = true,
            session: URLSession = .shared
        ) {
            let device = deviceKey ?? DeviceKey()
            self.init(
                mode: mode, apiKey: .environment,
                publishableKeyProvider: { try await publishableKey(device) }, deviceKey: device,
                model: model, baseURL: baseURL, timeout: timeout, maxRetries: maxRetries,
                cache: nil,
                store: cache, cacheTimeout: cacheTimeout, onCacheError: onCacheError,
                splitLongTexts: splitLongTexts, session: session,
                sleep: { try await Task.sleep(for: $0) }, now: monotonicNow)
        }
    #endif
}

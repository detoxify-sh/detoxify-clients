import Foundation
import Testing

@testable import DetoxifySh

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// What a client does with a store in place of its memory cache. The keys, the values and the
// numbers come from conformance/cache.json, which every client checks, so that clients in
// different languages can share one store.

struct CacheFile: Decodable {
    struct Key: Decodable, Sendable, CustomTestStringConvertible {
        var baseUrl: String
        var text: String
        var key: String

        var testDescription: String { key }
    }

    struct ModelKey: Decodable, Sendable, CustomTestStringConvertible {
        var baseUrl: String
        var model: String
        var text: String
        var key: String

        var testDescription: String { key }
    }

    struct Value: Decodable, Sendable, CustomTestStringConvertible {
        var value: String
        var result: AnalyzeResult

        var testDescription: String { value }
    }

    var keyPrefix: String
    var modelKeyPrefix: String
    var ttlSeconds: Int
    var timeoutMs: Int
    var keys: [Key]
    var modelKeys: [ModelKey]
    var values: [Value]
    var invalidValues: [String]
}

let cacheFile: CacheFile = {
    // #filePath is .../clients/swift/Tests/DetoxifyShTests/CacheStoreTests.swift.
    let clients = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let data = try! Data(contentsOf: clients.appendingPathComponent("conformance/cache.json"))
    return try! JSONDecoder().decode(CacheFile.self, from: data)
}()

/// A store in memory that records what it was asked, and can be made to fail or never answer.
final class FakeStore: CacheStore {
    enum Behaviour: Sendable {
        case works
        case fails
        /// Never answers, and ignores cancellation.
        case hangs
    }

    struct Failed: Error {}

    struct Write: Sendable, Equatable {
        var key: String
        var value: String
        var ttlSeconds: Int
    }

    let behaviour: Behaviour
    let kept = Locked<[String: String]>([:])
    let reads = Locked<[String]>([])
    let writes = Locked<[Write]>([])

    init(_ behaviour: Behaviour = .works) { self.behaviour = behaviour }

    func get(_ key: String) async throws -> String? {
        reads.withValue { $0.append(key) }
        try await behave()
        return kept.current[key]
    }

    func set(_ key: String, value: String, ttlSeconds: Int) async throws {
        writes.withValue { $0.append(Write(key: key, value: value, ttlSeconds: ttlSeconds)) }
        try await behave()
        kept.withValue { $0[key] = value }
    }

    private func behave() async throws {
        switch behaviour {
        case .works: return
        case .fails: throw Failed()
        // Never resumed, on purpose: this is the store that cannot be stopped. (An unsafe
        // continuation, because a checked one reports the leak.)
        case .hangs: await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        }
    }
}

/// What a client's `onCacheError` heard.
final class Heard: Sendable {
    let failures = Locked<[(error: any Error, operation: CacheOperation)]>([])

    var handler: CacheErrorHandler {
        { error, operation in self.failures.withValue { $0.append((error, operation)) } }
    }

    var operations: [CacheOperation] { failures.current.map(\.operation) }
}

private func client(
    host: String,
    store: any CacheStore,
    cacheTimeout: Duration = DetoxifyClient.defaultCacheTimeout,
    onCacheError: CacheErrorHandler? = nil,
    calls: Locked<Int> = Locked(0)
) -> DetoxifyClient {
    DetoxifyClient(
        apiKey: "dtx_test",
        baseURL: URL(string: "https://\(host)")!,
        maxRetries: 0,
        cache: store,
        cacheTimeout: cacheTimeout,
        onCacheError: onCacheError,
        session: StubProtocol.session(host: host) { _ in
            calls.withValue { $0 += 1 }
            return (200, [:], scoresBody())
        }
    )
}

@Suite struct CacheFormatTests {
    @Test func agreesWithTheSharedNumbers() {
        #expect(DetoxifyClient.cacheKeyPrefix == cacheFile.keyPrefix)
        #expect(DetoxifyClient.modelCacheKeyPrefix == cacheFile.modelKeyPrefix)
        #expect(DetoxifyClient.cacheTTLSeconds == cacheFile.ttlSeconds)
        #expect(DetoxifyClient.defaultCacheTimeout == .milliseconds(cacheFile.timeoutMs))
    }

    @Test(arguments: cacheFile.keys)
    func makesTheSharedKey(_ example: CacheFile.Key) {
        let base = URL(string: example.baseUrl)!
        #expect(DetoxifyClient.cacheKey(baseURL: base, text: example.text) == example.key)
        // A slash at the end of the address, or several, changes nothing.
        let slashed = URL(string: example.baseUrl + "//")!
        #expect(DetoxifyClient.cacheKey(baseURL: slashed, text: example.text) == example.key)
    }

    @Test(arguments: cacheFile.modelKeys)
    func makesTheSharedKeyOfARequestThatNamesAModel(_ example: CacheFile.ModelKey) {
        let base = URL(string: example.baseUrl)!
        let key = DetoxifyClient.cacheKey(baseURL: base, text: example.text, model: example.model)
        #expect(key == example.key)
        let slashed = URL(string: example.baseUrl + "//")!
        #expect(
            DetoxifyClient.cacheKey(baseURL: slashed, text: example.text, model: example.model)
                == example.key)
        // Never the key of the same text with no model.
        #expect(key != DetoxifyClient.cacheKey(baseURL: base, text: example.text))
    }

    @Test(arguments: cacheFile.values)
    func readsTheSharedValues(_ example: CacheFile.Value) {
        #expect(DetoxifyClient.decodeCached(example.value) == example.result)
    }

    @Test(arguments: cacheFile.invalidValues)
    func readsAnInvalidValueAsAMiss(_ value: String) {
        #expect(DetoxifyClient.decodeCached(value) == nil)
    }

    @Test func writesTheAPIsOwnJSONAndNothingElse() throws {
        for example in cacheFile.values {
            let written = try DetoxifyClient.encodeCached(example.result)
            #expect(DetoxifyClient.decodeCached(written) == example.result)
            #expect(!written.contains(" ") && !written.contains("\n"))
            let json = try JSONDecoder().decode(JSON.self, from: Data(written.utf8))
            guard case .object(let fields) = json, case .object(let scores)? = fields["scores"]
            else {
                Issue.record("not an object with scores: \(written)")
                continue
            }
            #expect(Set(fields.keys) == ["model", "scores"])
            // The scores the result has: all six for the default model, fewer for another.
            guard case .object(let expected) = try JSON.from(example.result.scores) else {
                Issue.record("the scores are not an object")
                continue
            }
            #expect(scores == expected)
            #expect(example.result.model != "original" || scores.count == 6)
        }
    }

    @Test func writesAOneScoreResultWithThatScoreAlone() throws {
        let result = AnalyzeResult(model: "textdetox", scores: Scores(toxicity: 0.9))
        #expect(
            try DetoxifyClient.encodeCached(result)
                == #"{"model":"textdetox","scores":{"toxicity":0.9}}"#)
    }

    @Test func writesTheScoresInTheAPIsOrder() throws {
        let written = try DetoxifyClient.encodeCached(
            AnalyzeResult(
                model: "original",
                scores: Scores(
                    toxicity: 0.5, severeToxicity: 0.5, obscene: 0.5, threat: 0.5, insult: 0.5,
                    identityAttack: 0.5)))
        #expect(
            written
                == #"{"model":"original","scores":{"toxicity":0.5,"severe_toxicity":0.5,"#
                + #""obscene":0.5,"threat":0.5,"insult":0.5,"identity_attack":0.5}}"#)
    }
}

@Suite struct CacheStoreTests {
    @Test func sharesAHitBetweenTwoClients() async throws {
        let store = FakeStore()
        let calls = Locked(0)
        let first = client(host: "store-shared.test", store: store, calls: calls)
        let second = client(host: "store-shared.test", store: store, calls: calls)
        let fetched = try await first.analyze("same")
        let cached = try await second.analyze("same")
        #expect(fetched == cached)
        #expect(calls.current == 1)
    }

    @Test func keepsResultsInTheStoreAndNotInMemory() async throws {
        let store = FakeStore()
        let calls = Locked(0)
        let client = client(host: "store-only.test", store: store, calls: calls)
        _ = try await client.analyze("text")
        store.kept.withValue { $0.removeAll() }
        _ = try await client.analyze("text")
        #expect(calls.current == 2)
    }

    @Test func keepsAModelsResultApartFromAnothersAndFromNoModels() async throws {
        let store = FakeStore()
        let calls = Locked(0)
        let client = client(host: "store-models.test", store: store, calls: calls)
        _ = try await client.analyze("same")
        _ = try await client.analyze("same", model: "textdetox")
        _ = try await client.analyze("same", model: "original")
        #expect(calls.current == 3)
        _ = try await client.analyze("same")
        _ = try await client.analyze("same", model: "textdetox")
        _ = try await client.analyze("same", model: "original")
        #expect(calls.current == 3)
        let base = client.baseURL
        #expect(
            Set(store.kept.current.keys) == [
                DetoxifyClient.cacheKey(baseURL: base, text: "same"),
                DetoxifyClient.cacheKey(baseURL: base, text: "same", model: "textdetox"),
                DetoxifyClient.cacheKey(baseURL: base, text: "same", model: "original"),
            ])
    }

    @Test func neverHoldsTheText() async throws {
        let store = FakeStore()
        let text = "a sentence nobody else should read"
        let client = client(host: "store-text.test", store: store)
        let result = try await client.analyze(text)
        let key = DetoxifyClient.cacheKey(baseURL: client.baseURL, text: text)
        #expect(store.reads.current == [key])
        // Encoded outside the expectation: Swift 6.0's #expect takes no call that can throw.
        let written = try DetoxifyClient.encodeCached(result)
        #expect(
            store.writes.current == [
                FakeStore.Write(key: key, value: written, ttlSeconds: cacheFile.ttlSeconds)
            ])
        for (key, value) in store.kept.current {
            #expect(!key.contains("sentence") && !value.contains("sentence"))
            #expect(!value.contains("dtx_test"))
        }
    }

    @Test func givesEachSegmentAKeyOfItsOwn() async throws {
        let store = FakeStore()
        let calls = Locked(0)
        let client = client(host: "store-segments.test", store: store, calls: calls)
        let text = String(repeating: "A sentence. ", count: 1200)  // 14,400 code units
        let segments = try await client.analyzeSegments(text).count
        #expect(segments == 2)
        #expect(Set(store.writes.current.map(\.key)).count == segments)
        _ = try await client.analyze(text)
        #expect(calls.current == segments)
    }

    @Test func neverKeepsAnError() async throws {
        let store = FakeStore()
        let client = DetoxifyClient(
            apiKey: "dtx_test", baseURL: URL(string: "https://store-error.test")!, maxRetries: 0,
            cache: store,
            session: StubProtocol.session(host: "store-error.test") { _ in
                (400, [:], errorBody("invalid_request"))
            })
        for _ in 0..<2 {
            await #expect(throws: DetoxifyError.self) { try await client.analyze("bad") }
        }
        #expect(store.reads.current.count == 2)
        #expect(store.writes.current.isEmpty)
        #expect(StubProtocol.requests(host: "store-error.test").count == 2)
    }

    @Test func replacesAValueThatIsNotAResult() async throws {
        for (index, invalid) in cacheFile.invalidValues.enumerated() {
            let store = FakeStore()
            let heard = Heard()
            let calls = Locked(0)
            let client = client(
                host: "store-corrupt-\(index).test", store: store, onCacheError: heard.handler,
                calls: calls)
            let key = DetoxifyClient.cacheKey(baseURL: client.baseURL, text: "text")
            store.kept.withValue { $0[key] = invalid }
            let result = try await client.analyze("text")
            #expect(calls.current == 1)
            #expect(store.kept.current[key].flatMap(DetoxifyClient.decodeCached) == result)
            // A miss, not a failure of the store.
            #expect(heard.operations.isEmpty)
        }
    }

    @Test func aStoreThatThrowsNeverFailsACall() async throws {
        let heard = Heard()
        let calls = Locked(0)
        let client = client(
            host: "store-throws.test", store: FakeStore(.fails), onCacheError: heard.handler,
            calls: calls)
        _ = try await client.analyze("text")
        _ = try await client.analyze("text")
        #expect(calls.current == 2)
        #expect(heard.operations == [.get, .set, .get, .set])
        #expect(heard.failures.current.allSatisfy { $0.error is FakeStore.Failed })
        // And with nobody listening.
        let quiet = DetoxifyClient(
            apiKey: "dtx_test", baseURL: URL(string: "https://store-quiet.test")!,
            cache: FakeStore(.fails),
            session: StubProtocol.session(host: "store-quiet.test") { _ in (200, [:], scoresBody())
            }
        )
        _ = try await quiet.analyze("text")
    }

    @Test func givesUpOnAStoreThatNeverAnswers() async throws {
        let heard = Heard()
        let calls = Locked(0)
        let client = client(
            host: "store-hangs.test", store: FakeStore(.hangs), cacheTimeout: .milliseconds(50),
            onCacheError: heard.handler, calls: calls)
        #expect(client.cacheTimeout == .milliseconds(50))
        let clock = ContinuousClock()
        let started = clock.now
        _ = try await client.analyze("text")
        // Two waits of 50 ms and a stubbed request: far from the store's forever.
        #expect(clock.now - started < .seconds(5))
        #expect(calls.current == 1)
        #expect(heard.operations == [.get, .set])
        let timeouts = heard.failures.current.compactMap { $0.error as? CacheTimeoutError }
        #expect(
            timeouts == [
                CacheTimeoutError(operation: .get, timeout: .milliseconds(50)),
                CacheTimeoutError(operation: .set, timeout: .milliseconds(50)),
            ])
        #expect("\(timeouts[0])".contains("get"))
    }

    @Test func waitsTwoHundredAndFiftyMillisecondsUnlessTold() {
        let client = client(host: "store-default.test", store: FakeStore())
        #expect(client.cacheTimeout == .milliseconds(250))
    }

    @Test func aClientSetUpWrongDoesNotReadTheStore() async throws {
        let store = FakeStore()
        let host = "store-refused.test"
        _ = try await client(host: host, store: store).analyze("text")
        let refused = DetoxifyClient(
            mode: .client, apiKey: "dtx_test", baseURL: URL(string: "https://\(host)")!,
            cache: store,
            session: StubProtocol.session(host: host) { _ in (200, [:], scoresBody()) }
        )
        let error = await thrownError { try await refused.analyze("text") }
        #expect(error?.code == "invalid_configuration")
        #expect(store.reads.current.count == 1)
    }

    @Test func clientModeKeepsResultsAndNeverThePublishableKey() async throws {
        let store = FakeStore()
        let host = "store-client-mode.test"
        let session = StubProtocol.session(host: host) { _ in (200, [:], scoresBody()) }
        let url = URL(string: "https://\(host)")!
        let fixed = DetoxifyClient(
            publishableKey: "dtxp_fixed", baseURL: url, cache: store, session: session)
        let fetching = DetoxifyClient(
            publishableKey: { "dtxp_fetched" }, baseURL: url, cache: store, session: session)
        #expect(fixed.mode == .client && fetching.mode == .client)
        _ = try await fixed.analyze("one")
        _ = try await fetching.analyze("one")
        _ = try await fetching.analyze("two")
        #expect(StubProtocol.requests(host: host).count == 2)
        #expect(store.kept.current.count == 2)
        for (key, value) in store.kept.current {
            #expect(!key.contains("dtxp_") && !value.contains("dtxp_"))
        }
    }

    @Test func aCancelledCallIsNotTheStoresFailure() async throws {
        let heard = Heard()
        let client = client(
            host: "store-cancel.test", store: FakeStore(.hangs), cacheTimeout: .seconds(30),
            onCacheError: heard.handler)
        let call = Task { try await client.analyze("text") }
        try await Task.sleep(for: .milliseconds(50))
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        #expect(heard.operations.isEmpty)
    }
}

// MARK: - The README's store for an app

/// The store the README shows for an app, word for word: a file for each result in a folder,
/// so results outlast the app's run. Kept here so that what the README shows compiles and
/// works.
struct FileCacheStore: CacheStore {
    /// Such as the app's caches folder, which the system empties when space is short.
    let directory: URL

    private struct Entry: Codable {
        var value: String
        var expiresAt: Date
    }

    func get(_ key: String) async throws -> String? {
        guard let data = try? Data(contentsOf: file(key)) else { return nil }
        let entry = try JSONDecoder().decode(Entry.self, from: data)
        return entry.expiresAt > Date() ? entry.value : nil
    }

    func set(_ key: String, value: String, ttlSeconds: Int) async throws {
        let entry = Entry(value: value, expiresAt: Date().addingTimeInterval(Double(ttlSeconds)))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(entry).write(to: file(key), options: .atomic)
    }

    private func file(_ key: String) -> URL {
        // A key is "detoxify:v1:" and a hash; a colon is not welcome in every file name.
        directory.appendingPathComponent(key.replacingOccurrences(of: ":", with: "-"))
    }
}

@Suite struct FileCacheStoreTests {
    private func withDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("detoxify-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }

    @Test func keepsAResultBetweenClients() async throws {
        try await withDirectory { directory in
            let calls = Locked(0)
            let heard = Heard()
            let text = "kept on the device"
            for _ in 0..<2 {
                // A new client and a new store each time, as when the app starts again.
                let client = client(
                    host: "store-file.test", store: FileCacheStore(directory: directory),
                    onCacheError: heard.handler, calls: calls)
                _ = try await client.analyze(text)
            }
            #expect(calls.current == 1)
            #expect(heard.operations.isEmpty)
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(files.count == 1)
            for file in files {
                #expect(!file.contains(":"))
                let contents = try String(
                    contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
                #expect(!contents.contains("device"))
            }
        }
    }

    @Test func forgetsAResultPastItsTime() async throws {
        try await withDirectory { directory in
            let store = FileCacheStore(directory: directory)
            #expect(try await store.get("detoxify:v1:none") == nil)
            try await store.set("detoxify:v1:kept", value: "value", ttlSeconds: 60)
            try await store.set("detoxify:v1:past", value: "value", ttlSeconds: -1)
            #expect(try await store.get("detoxify:v1:kept") == "value")
            #expect(try await store.get("detoxify:v1:past") == nil)
        }
    }
}

import Foundation
import Testing

@testable import DetoxifySh

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A client for a stub host, with no real waits and a clock the test moves.
private func client(
    host: String,
    apiKey: String? = "dtx_test",
    maxRetries: Int = 2,
    cache: CacheOptions? = .default,
    clock: Locked<Duration> = Locked(.zero),
    _ handler: @escaping StubProtocol.Handler
) -> DetoxifyClient {
    DetoxifyClient(
        apiKey: .given(apiKey),
        baseURL: URL(string: "https://\(host)")!,
        timeout: .seconds(5),
        maxRetries: maxRetries,
        cache: cache,
        session: StubProtocol.session(host: host, handler),
        sleep: { _ in },
        now: { clock.current }
    )
}

private func ok(_: StubProtocol.Seen) -> (status: Int, headers: [String: String], body: Data) {
    (200, ["content-type": "application/json"], scoresBody())
}

@Suite struct ClientTests {
    @Test func callsTheGivenBaseURLWithoutADoubledSlash() async throws {
        #expect(DetoxifyClient.defaultBaseURL.absoluteString == "https://api.detoxify.sh")
        let client = DetoxifyClient(
            apiKey: nil,
            baseURL: URL(string: "https://slash.test/")!,
            session: StubProtocol.session(host: "slash.test", ok)
        )
        _ = try await client.analyze("hi")
        #expect(
            StubProtocol.requests(host: "slash.test").map(\.url.absoluteString) == [
                "https://slash.test/v1/analyze"
            ])
    }

    @Test func decodesScoresWithSwiftNames() async throws {
        let result = try await client(host: "decode.test", ok).analyze("hi")
        #expect(
            result
                == AnalyzeResult(
                    model: "original",
                    scores: Scores(
                        toxicity: 0.1, severeToxicity: 0.1, obscene: 0.1, threat: 0.1, insult: 0.1,
                        identityAttack: 0.1)))
    }

    @Test func readsRetryAfterAsAnHTTPDateToo() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let later = now.addingTimeInterval(30)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        #expect(
            DetoxifyClient.parseRetryAfter(formatter.string(from: later), now: now) == .seconds(30))
        #expect(
            DetoxifyClient.parseRetryAfter(
                formatter.string(from: now.addingTimeInterval(-5)), now: now) == .zero)
        #expect(DetoxifyClient.parseRetryAfter("7") == .seconds(7))
        #expect(DetoxifyClient.parseRetryAfter("soon") == nil)
        #expect(DetoxifyClient.parseRetryAfter("") == nil)
        #expect(DetoxifyClient.parseRetryAfter(nil) == nil)
    }

    @Test func keepsTheNetworkFailureUnderneath() async throws {
        let client = client(host: "down.test", maxRetries: 0) { _ in
            throw URLError(.cannotConnectToHost)
        }
        let error = await #expect(throws: DetoxifyError.self) { try await client.analyze("hi") }
        #expect(error?.kind == .network)
        #expect((error?.underlyingError as? URLError)?.code == .cannotConnectToHost)
    }

    @Test func throwsCancellationWhenTheCallerCancelsDuringAWait() async throws {
        let calls = Locked(0)
        let client = DetoxifyClient(
            apiKey: .given(nil),
            baseURL: URL(string: "https://cancel.test")!,
            timeout: .seconds(5),
            maxRetries: 2,
            cache: nil,
            session: StubProtocol.session(host: "cancel.test") { _ in
                calls.withValue { $0 += 1 }
                return (503, [:], errorBody("overloaded"))
            },
            sleep: { try await Task.sleep(for: $0) },
            now: monotonicNow
        )
        let task = Task { try await client.analyze("hi") }
        // Cancel once the first attempt has been answered, so the client is waiting to retry.
        for _ in 0..<500 where calls.current == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(calls.current == 1)
    }

    @Test func describesAnErrorWithoutTheRequest() {
        let error = DetoxifyError(
            kind: .quotaExceeded, code: "quota_exceeded", status: 429, message: "Used up.")
        #expect("\(error)" == "DetoxifyError.quotaExceeded (quota_exceeded, HTTP 429): Used up.")
        #expect(error.localizedDescription == "\(error)")
    }

    @Test func mapsEveryCodeToItsKind() {
        #expect(DetoxifyError.kind(for: "payload_too_large") == .invalidRequest)
        #expect(DetoxifyError.kind(for: "anonymous_quota_exceeded") == .quotaExceeded)
        #expect(DetoxifyError.kind(for: "internal_error") == .serviceUnavailable)
        #expect(DetoxifyError.kind(for: "brand_new_code") == .other)
    }

    @Test func sendsAUserAgentNamingThisClient() {
        #expect(DetoxifyClient.userAgent.hasPrefix("detoxify-sh-swift/\(detoxifyVersion) (swift; "))
    }
}

@Suite struct ClientCacheTests {
    private static func counting(_ calls: Locked<Int>, toxicity: Double = 0.1)
        -> StubProtocol.Handler
    {
        { _ in
            calls.withValue { $0 += 1 }
            return (200, [:], scoresBody(toxicity: toxicity))
        }
    }

    @Test func answersTheSameTextFromTheCache() async throws {
        let calls = Locked(0)
        let client = client(host: "cache-hit.test", Self.counting(calls))
        let first = try await client.analyze("same")
        let second = try await client.analyze("same")
        _ = try await client.analyze("other")
        #expect(first == second)
        #expect(calls.current == 2)
    }

    @Test func refetchesAfterMaxAgeFromWhenItWasFetched() async throws {
        let calls = Locked(0)
        let clock = Locked<Duration>(.zero)
        let client = client(
            host: "cache-age.test", cache: CacheOptions(maxAge: .seconds(10)), clock: clock,
            Self.counting(calls))
        _ = try await client.analyze("text")
        clock.withValue { $0 = .seconds(9) }
        _ = try await client.analyze("text")  // read, which must not extend its life
        clock.withValue { $0 = .seconds(10) }
        _ = try await client.analyze("text")
        #expect(calls.current == 2)
    }

    @Test func neverKeepsAnError() async throws {
        let calls = Locked(0)
        let client = client(host: "cache-error.test", maxRetries: 0) { _ in
            calls.withValue { $0 += 1 }
            return (400, [:], errorBody("invalid_request"))
        }
        for _ in 0..<2 {
            await #expect(throws: DetoxifyError.self) { try await client.analyze("bad") }
        }
        #expect(calls.current == 2)
    }

    @Test(arguments: [nil, CacheOptions(maxSize: 0)])
    func canBeTurnedOff(_ cache: CacheOptions?) async throws {
        let calls = Locked(0)
        let host = cache == nil ? "cache-nil.test" : "cache-zero.test"
        let client = client(host: host, cache: cache, Self.counting(calls))
        _ = try await client.analyze("text")
        _ = try await client.analyze("text")
        #expect(calls.current == 2)
    }

    @Test func tellsApartTextsSwiftConsidersEqual() async throws {
        let calls = Locked(0)
        let client = client(host: "cache-nfc.test", Self.counting(calls))
        #expect("\u{E9}" == "e\u{301}")
        _ = try await client.analyze("\u{E9}")
        _ = try await client.analyze("e\u{301}")
        #expect(calls.current == 2)
    }

    @Test func doesNotShareCallsInFlight() async throws {
        let calls = Locked(0)
        let client = client(host: "cache-flight.test") { _ in
            calls.withValue { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.2)
            return (200, [:], scoresBody())
        }
        async let first = client.analyze("together")
        async let second = client.analyze("together")
        _ = try await (first, second)
        #expect(calls.current == 2)
    }
}

extension UsesEnvironment {
    @Suite struct KeyTests {
        @Test func readsTheKeyFromTheEnvironmentWhenOmitted() async throws {
            try await withEnvironmentKey("dtx_from_env") {
                let client = DetoxifyClient(
                    baseURL: URL(string: "https://env-key.test")!,
                    session: StubProtocol.session(host: "env-key.test", ok))
                _ = try await client.analyze("hi")
            }
            #expect(
                StubProtocol.requests(host: "env-key.test").first?.headers["Authorization"]
                    == "Bearer dtx_from_env")
        }

        @Test func sendsNoKeyWhenGivenNilWhateverTheEnvironmentHolds() async throws {
            try await withEnvironmentKey("dtx_from_env") {
                let client = DetoxifyClient(
                    apiKey: nil,
                    baseURL: URL(string: "https://nil-key.test")!,
                    session: StubProtocol.session(host: "nil-key.test", ok))
                _ = try await client.analyze("hi")
            }
            #expect(
                StubProtocol.requests(host: "nil-key.test").first?.headers["Authorization"] == nil)
        }

        @Test func treatsAnEmptyKeyAsNone() async throws {
            try await withEnvironmentKey("") {
                #expect(DetoxifyClient.environmentAPIKey == "")
                let client = DetoxifyClient(
                    baseURL: URL(string: "https://empty-key.test")!,
                    session: StubProtocol.session(host: "empty-key.test", ok))
                _ = try await client.analyze("hi")
            }
            #expect(
                StubProtocol.requests(host: "empty-key.test").first?.headers["Authorization"] == nil
            )
        }
    }
}

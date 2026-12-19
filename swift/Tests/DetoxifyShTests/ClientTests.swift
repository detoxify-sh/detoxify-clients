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
    model: String? = nil,
    maxRetries: Int = 2,
    cache: CacheOptions? = .default,
    clock: Locked<Duration> = Locked(.zero),
    _ handler: @escaping StubProtocol.Handler
) -> DetoxifyClient {
    DetoxifyClient(
        apiKey: .given(apiKey),
        model: model,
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
    // The client's own timer bounds an attempt. URLSession's is only behind it, and off
    // Apple's platforms it is counted in whole seconds, rounding down: 200 milliseconds
    // would be none, and the attempt would fail before it was sent.
    @Test func givesTheSessionAWholeSecondTimeoutLaterThanItsOwn() async throws {
        for (name, timeout, backstop) in [
            ("short", Duration.milliseconds(200), 2.0), ("uneven", .milliseconds(1500), 3.0),
            ("whole", .seconds(30), 31.0),
        ] {
            let host = "timeout-\(name).test"
            let client = DetoxifyClient(
                apiKey: nil, baseURL: URL(string: "https://\(host)")!, timeout: timeout,
                session: StubProtocol.session(host: host, ok))

            // With other tests running, an attempt given 200 milliseconds may run out of
            // them and be made again: every attempt carries the same timeout.
            _ = try? await client.analyze("hi")
            let seen = StubProtocol.requests(host: host).map(\.timeoutInterval)

            #expect(!seen.isEmpty && seen.allSatisfy { $0 == backstop }, "\(name): \(seen)")
        }
    }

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
                    model: "detoxify",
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
        let error = await thrownError { try await client.analyze("hi") }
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
        #expect(DetoxifyError.kind(for: "key_not_allowed") == .permissionDenied)
        #expect(DetoxifyError.kind(for: "model_not_allowed") == .permissionDenied)
        #expect(DetoxifyError.kind(for: "plan_required") == .permissionDenied)
        #expect(DetoxifyError.kind(for: "not_found") == .other)
        #expect(DetoxifyError.kind(for: "anonymous_quota_exceeded") == .quotaExceeded)
        #expect(DetoxifyError.kind(for: "internal_error") == .serviceUnavailable)
        #expect(DetoxifyError.kind(for: "brand_new_code") == .other)
    }

    @Test func readsEveryModelsAnswerByOneRule() async throws {
        // The default model's answer with one score is a result, as another model's is.
        let one = client(host: "one-score.test", maxRetries: 0, cache: nil) { _ in
            (200, [:], Data(#"{"model":"detoxify","scores":{"toxicity":0.4}}"#.utf8))
        }
        let result = try await one.analyze("hi")
        #expect(result == AnalyzeResult(model: "detoxify", scores: Scores(toxicity: 0.4)))
        // Without toxicity there is no result, whatever else the answer has.
        let none = client(host: "no-toxicity.test", maxRetries: 0, cache: nil) { _ in
            (200, [:], Data(#"{"model":"detoxify","scores":{"insult":0.7}}"#.utf8))
        }
        let error = await thrownError { try await none.analyze("hi") }
        #expect(error?.code == "unexpected_response")
    }

    @Test func namesTheModelOnlyWhenOneIsInForce() async throws {
        let host = "model-body.test"
        let client = client(host: host, model: "textdetox", cache: nil) { _ in
            (200, [:], Data(#"{"model":"textdetox","scores":{"toxicity":0.2}}"#.utf8))
        }
        let result = try await client.analyze("hi")
        #expect(result == AnalyzeResult(model: "textdetox", scores: Scores(toxicity: 0.2)))
        #expect(result.scores.insult == nil)
        _ = try await client.analyzeSegments("hi", model: "a-later-model")
        _ = try await DetoxifyClient(
            apiKey: nil, baseURL: client.baseURL, cache: nil,
            session: StubProtocol.session(host: host) { _ in (200, [:], scoresBody()) }
        ).analyze("hi")
        let bodies = try StubProtocol.requests(host: host).map {
            try JSONDecoder().decode([String: String].self, from: $0.body)
        }
        #expect(
            bodies == [
                ["text": "hi", "model": "textdetox"], ["text": "hi", "model": "a-later-model"],
                ["text": "hi"],
            ])
    }

    @Test func refusesAnEmptyModelBeforeAnythingIsSent() async throws {
        let host = "model-empty.test"
        let named = client(host: host, model: "", ok)
        let unnamed = client(host: host, ok)
        for call in [
            { try await named.analyze("hi") }, { try await unnamed.analyze("hi", model: "") },
            { try await unnamed.analyzeSegments("hi", model: "").first! },
        ] as [@Sendable () async throws -> AnalyzeResult] {
            #expect(await thrownError(call)?.code == "invalid_configuration")
        }
        #expect(StubProtocol.requests(host: host).isEmpty)
    }

    @Test func splitsAtTheLimitOfTheModelInForce() {
        #expect(DetoxifyClient.maxTextLength(for: nil) == DetoxifyClient.maxTextLength)
        #expect(DetoxifyClient.maxTextLength(for: "detoxify") == DetoxifyClient.maxTextLength)
        #expect(DetoxifyClient.maxTextLength(for: "unbiased") == 2_000)
        #expect(DetoxifyClient.maxTextLength(for: "textdetox") == 1_500)
        #expect(DetoxifyClient.maxTextLength(for: "a-later-model") == DetoxifyClient.maxTextLength)
    }

    @Test func returnsTheHighestOfEachScoreTheFirstSegmentHas() {
        var scores = Scores(toxicity: 0.2, insult: 0.6)
        scores.raise(to: Scores(toxicity: 0.9, threat: 0.8))
        scores.raise(to: Scores(toxicity: 0.1, insult: 0.7))
        #expect(scores == Scores(toxicity: 0.9, insult: 0.7))
    }

    @Test func returnsASeventhScoreFromAModelThatHasOneTheHighestAmongSegments() async throws {
        let host = "seven-scores.test"
        let client = client(host: host, model: "unbiased", cache: nil) { request in
            // The first segment is all "a" and the second all "b".
            let sexualExplicit =
                String(decoding: request.body, as: UTF8.self).contains("b") ? 0.7 : 0.2
            let body =
                #"{"model":"unbiased","scores":{"toxicity":0.1,"severe_toxicity":0.1,"obscene":0.1,"#
                + #""threat":0.1,"insult":0.1,"identity_attack":0.1,"sexual_explicit":\#(sexualExplicit)}}"#
            return (200, [:], Data(body.utf8))
        }
        // Longer than the model takes at once, so it is sent as two segments.
        let text = String(repeating: "a", count: 1_500) + " " + String(repeating: "b", count: 1_500)
        let result = try await client.analyze(text)
        #expect(StubProtocol.requests(host: host).count == 2)
        #expect(result.scores.sexualExplicit == 0.7)
        // Written last, where every client writes it, and never asked of the default model.
        #expect(try DetoxifyClient.encodeCached(result).hasSuffix(#","sexual_explicit":0.7}}"#))
        #expect(DetoxifyClient.decodeCached(String(decoding: scoresBody(), as: UTF8.self)) != nil)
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

    @Test func keepsAModelsResultApartFromAnothers() async throws {
        let calls = Locked(0)
        let client = client(host: "cache-models.test", Self.counting(calls))
        _ = try await client.analyze("same")
        _ = try await client.analyze("same", model: "textdetox")
        #expect(calls.current == 2)
        // No model named and the default model named are one entry.
        _ = try await client.analyze("same", model: "detoxify")
        _ = try await client.analyze("same")
        _ = try await client.analyze("same", model: "textdetox")
        #expect(calls.current == 2)
        // The client's own model and a call's are one model to the cache.
        let named = DetoxifyClient(
            apiKey: nil, model: "textdetox", baseURL: URL(string: "https://cache-named.test")!,
            session: StubProtocol.session(host: "cache-named.test", Self.counting(calls)))
        _ = try await named.analyze("same")
        _ = try await named.analyze("same", model: "textdetox")
        #expect(calls.current == 3)
    }

    @Test func neverTakesATextForAModelAndAText() {
        // "ab" + "c" and "a" + "bc" are the same bytes unless the key says where the model ends.
        #expect(ResultCache.key("c", "ab") != ResultCache.key("bc", "a"))
        #expect(ResultCache.key("1:ab", nil) != ResultCache.key("b", "a"))
        #expect(ResultCache.key("a", nil) == ResultCache.key("a", "detoxify"))
        #expect(ResultCache.key("a", nil) != ResultCache.key("a", "textdetox"))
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

import Foundation
import Testing

@testable import DetoxifySh

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A client for a stub host, in server mode, whose waits are `sleep`.
private func client(
    host: String,
    mode: Mode = .server,
    store: (any CacheStore)? = nil,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in },
    _ handler: @escaping StubProtocol.Handler
) -> DetoxifyClient {
    DetoxifyClient(
        mode: mode,
        apiKey: .given(mode == .server ? "dtx_test" : nil),
        baseURL: URL(string: "https://\(host)")!,
        timeout: .seconds(5),
        maxRetries: 2,
        cache: .default,
        store: store,
        session: StubProtocol.session(host: host, handler),
        sleep: sleep,
        now: monotonicNow
    )
}

private let json = ["content-type": "application/json"]

private func accepted(_ id: String) -> Data {
    Data(#"{"id":"\#(id)","status":"pending","environment":"production"}"#.utf8)
}

private let pending = Data(#"{"id":"abc","status":"pending"}"#.utf8)

/// Answers a submission with a 202 and anything else with scores, noting which it was.
private func answering(_ sent: Locked<[String]>) -> StubProtocol.Handler {
    { request in
        if request.method == "GET" { return (200, json, pending) }
        let body = try JSONDecoder().decode([String: String].self, from: request.body)
        sent.withValue { $0.append(body["environment"] ?? "none") }
        return body["environment"] == nil
            ? (200, json, scoresBody())
            : (202, json, accepted(String(repeating: "a", count: 64)))
    }
}

@Suite struct AsyncCallsTests {
    @Test func neverAnswersSubmitFromTheCacheAndNeverFillsIt() async throws {
        let sent = Locked<[String]>([])
        let client = client(host: "submit-cache.test", answering(sent))

        // A result in the cache is not an answer to submit: the call must reach the API.
        _ = try await client.analyze("hello")
        let first = try await client.submit("hello", environment: "production")
        _ = try await client.submit("hello", environment: "production")
        #expect(sent.current == ["none", "production", "production"])
        #expect(
            first
                == Submission(
                    id: String(repeating: "a", count: 64), status: "pending",
                    environment: "production"))

        // And a submission is not a result: analyze of a text only submitted still asks.
        _ = try await client.submit("another", environment: "production")
        _ = try await client.submitLarge("a third", environment: "production")
        _ = try await client.analyze("another")
        _ = try await client.analyze("a third")
        #expect(sent.current.dropFirst(3) == ["production", "production", "none", "none"])
    }

    @Test func neverReadsOrWritesAStoreToSubmit() async throws {
        let sent = Locked<[String]>([])
        let store = FakeStore()
        let client = client(host: "submit-store.test", store: store, answering(sent))

        _ = try await client.analyze("hello")
        let reads = store.reads.current.count
        let writes = store.writes.current.count
        _ = try await client.submit("hello", environment: "production")
        _ = try await client.submitLarge("hello", environment: "production")
        _ = try await client.getResult(String(repeating: "a", count: 64))
        #expect(sent.current == ["none", "production", "production"])
        #expect(store.reads.current.count == reads)
        #expect(store.writes.current.count == writes)
    }

    @Test func sendsTheModelInForceWithTheEnvironment() async throws {
        let client = client(host: "submit-body.test") { _ in (202, json, accepted("abc")) }
        _ = try await client.submit("hello", environment: "development")
        _ = try await client.submit("hello", environment: "development", model: "unbiased")
        let bodies = try StubProtocol.requests(host: "submit-body.test").map {
            try JSONDecoder().decode([String: String].self, from: $0.body)
        }
        #expect(
            bodies == [
                ["text": "hello", "environment": "development"],
                ["text": "hello", "environment": "development", "model": "unbiased"],
            ])
    }

    @Test func cutsALongTextForSubmitLargeWhateverSplitLongTextsSays() async throws {
        let host = "submit-large.test"
        let client = DetoxifyClient(
            apiKey: "dtx_test", baseURL: URL(string: "https://\(host)")!, splitLongTexts: false,
            session: StubProtocol.session(host: host) { _ in (202, json, accepted("abc")) })
        let text = String(repeating: "word ", count: 500)
        let submissions = try await client.submitLarge(
            text, environment: "production", model: "textdetox")
        let sent = try StubProtocol.requests(host: host).map {
            try JSONDecoder().decode([String: String].self, from: $0.body)["text"] ?? ""
        }
        #expect(submissions.count == 2)
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { $0.utf16.count <= 1_500 })
        #expect(sent.joined() == text)
    }

    @Test func sendsAGetWithNoBodyAndNoContentTypeForAResult() async throws {
        let client = client(host: "get-result.test") { _ in (200, json, pending) }
        #expect(try await client.getResult("abc") == .pending(id: "abc"))
        let request = try #require(StubProtocol.requests(host: "get-result.test").first)
        #expect(request.method == "GET")
        #expect(request.url.absoluteString == "https://get-result.test/v1/results/abc")
        #expect(request.body.isEmpty)
        #expect(!request.headers.keys.contains { $0.lowercased() == "content-type" })
        #expect(request.headers["Authorization"] == "Bearer dtx_test")
        #expect(request.headers["User-Agent"] == DetoxifyClient.userAgent)
    }

    @Test func writesAnIdAsOneSegmentOfThePath() {
        #expect(DetoxifyClient.pathSegment("a/b c?é") == "a%2Fb%20c%3F%C3%A9")
        #expect(DetoxifyClient.pathSegment("AZaz09-._~") == "AZaz09-._~")
        #expect(
            DetoxifyClient.pathSegment("!'()*+,;=:@&$%#")
                == "%21%27%28%29%2A%2B%2C%3B%3D%3A%40%26%24%25%23")
        #expect(DetoxifyClient.pathSegment("😀") == "%F0%9F%98%80")
    }

    @Test func readsEachStateOfAResult() async throws {
        let bodies = Locked([
            #"{"id":"abc","status":"completed","result":{"model":"granite","scores":{"toxicity":0.5}}}"#,
            #"{"id":"abc","status":"failed","error":{"code":"analysis_timeout","message":"Late."}}"#,
            #"{"id":"abc","status":"completed"}"#,
            #"{"id":"abc","status":"failed","error":{"code":7}}"#,
            #"{"id":"abc","status":"cancelled"}"#,
        ])
        let client = client(host: "states.test") { _ in
            (200, json, Data(bodies.withValue { $0.removeFirst() }.utf8))
        }
        let completed = try await client.getResult("abc")
        #expect(
            completed
                == .completed(
                    id: "abc",
                    result: AnalyzeResult(model: "granite", scores: Scores(toxicity: 0.5))))
        #expect(completed.id == "abc")
        // A failed result is returned, not thrown.
        #expect(
            try await client.getResult("abc")
                == .failed(id: "abc", code: "analysis_timeout", message: "Late."))
        for _ in 0..<3 {
            let error = await thrownError { try await client.getResult("abc") }
            #expect(error?.code == "unexpected_response")
        }
        #expect(StubProtocol.requests(host: "states.test").count == 5)
    }

    @Test func refusesACallThatNamesNoEnvironmentOrNoIdBeforeSending() async throws {
        let client = client(host: "refused.test") { _ in (500, [:], Data()) }
        let errors = [
            await thrownError { try await client.submit("hello", environment: "") },
            await thrownError { try await client.submitLarge("hello", environment: "") },
            await thrownError {
                try await client.submit("hello", environment: "production", model: "")
            },
            await thrownError { try await client.getResult("") },
            await thrownError { try await client.waitForResult("") },
        ]
        for error in errors {
            #expect(error?.kind == .other)
            #expect(error?.code == "invalid_configuration")
            #expect(error?.status == nil)
        }
        #expect(StubProtocol.requests(host: "refused.test").isEmpty)
    }

    @Test func refusesEveryAsynchronousCallInClientMode() async throws {
        let client = client(host: "client-mode.test", mode: .client) { _ in (500, [:], Data()) }
        let errors = [
            await thrownError { try await client.submit("hello", environment: "production") },
            await thrownError { try await client.submitLarge("hello", environment: "production") },
            await thrownError { try await client.getResult("abc") },
            await thrownError { try await client.waitForResult("abc") },
        ]
        for error in errors { #expect(error?.code == "invalid_configuration") }
        #expect(StubProtocol.requests(host: "client-mode.test").isEmpty)
    }

    @Test func waitsHalfASecondThenDoublingToFive() async throws {
        let asked = Locked(0)
        let waits = Locked<[Duration]>([])
        let sleep: @Sendable (Duration) async throws -> Void = { wait in
            waits.withValue { $0.append(wait) }
        }
        let client = client(host: "waits.test", sleep: sleep) { _ in
            let ask = asked.withValue { count in
                count += 1
                return count
            }
            return ask < 7
                ? (200, json, pending)
                : (
                    200, json,
                    Data(#"{"id":"abc","status":"failed","error":{"code":"c","message":"m"}}"#.utf8)
                )
        }
        #expect(
            try await client.waitForResult("abc") == .failed(id: "abc", code: "c", message: "m"))
        #expect(
            waits.current == [
                .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(5), .seconds(5),
            ])
    }

    @Test func stopsWaitingWhenTheCallerCancels() async throws {
        let asked = Locked(0)
        let sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        let client = client(host: "wait-cancel.test", sleep: sleep) { _ in
            asked.withValue { $0 += 1 }
            return (200, json, pending)
        }
        let task = Task { try await client.waitForResult("abc", timeout: .seconds(600)) }
        // Cancel once the fourth ask has been answered, so the client is in a wait of seconds.
        for _ in 0..<1000 where asked.current < 4 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(asked.current == 4)
    }

    @Test func saysHowLongItWaitedWhenItGivesUp() async throws {
        let client = client(host: "wait-timeout.test") { _ in (200, json, pending) }
        let error = await thrownError {
            try await client.waitForResult("abc", timeout: .seconds(1))
        }
        #expect(error?.kind == .other)
        #expect(error?.code == "wait_timeout")
        #expect(error?.status == nil)
        #expect(error?.message.contains("0.5 seconds") == true)
        // Asked at once and after the one wait that fits; then nothing more is sent.
        #expect(StubProtocol.requests(host: "wait-timeout.test").count == 2)

        let whole = await thrownError {
            try await client.waitForResult("abc", timeout: .milliseconds(1500))
        }
        #expect(whole?.message.contains("after 1.5 seconds") == true)
        let none = await thrownError { try await client.waitForResult("abc", timeout: .zero) }
        #expect(none?.message.contains("after 0 seconds") == true)
    }

    @Test func leavesA202ToAnalyzeUnexpectedAndA200ToSubmit() async throws {
        let client = client(host: "statuses.test") { request in
            let body = try JSONDecoder().decode([String: String].self, from: request.body)
            return body["environment"] == nil
                ? (202, json, accepted("abc")) : (200, json, scoresBody())
        }
        let analyzed = await thrownError { try await client.analyze("hello") }
        let submitted = await thrownError {
            try await client.submit("hello", environment: "production")
        }
        #expect(analyzed?.code == "unexpected_response")
        #expect(analyzed?.status == 202)
        #expect(submitted?.code == "unexpected_response")
        #expect(submitted?.status == 200)
        // Neither is retried.
        #expect(StubProtocol.requests(host: "statuses.test").count == 2)
    }
}

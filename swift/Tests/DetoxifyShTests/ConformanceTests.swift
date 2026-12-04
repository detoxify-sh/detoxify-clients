import Foundation
import Testing

@testable import DetoxifySh

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// Plays every case in conformance/cases.json against this client, with the server
// (conformance/server.mjs) at DETOXIFY_CONFORMANCE_URL; without it, the suite is
// skipped. The rules for a runner are at the top of cases.json.
//
// A case's error class is the Node class name; here it is a `DetoxifyError.Kind`
// (`QuotaExceededError` is `.quotaExceeded`, `NetworkError` is `.network`, and the base
// `DetoxifyError` is `.other`).

struct ConformanceFile: Decodable {
    var apiKey: String
    var userAgent: String
    var maxTextLength: Int
    var cases: [ConformanceCase]
}

struct ConformanceCase: Decodable, Sendable, CustomTestStringConvertible {
    struct Client: Decodable, Sendable {
        var apiKey: String?
        var maxRetries: Int?
        var timeoutMs: Int?
        var splitLongTexts: Bool?
    }

    struct Run: Decodable, Sendable {
        var unit: String
        var times: Int
    }

    struct ExpectedError: Decodable, Sendable {
        var `class`: String
        var code: String?
        var status: Int?
        var message: String?
        var helpUrl: String?
        var details: JSON
        var retryAfter: Int?
    }

    struct Expect: Decodable, Sendable {
        var result: JSON?
        var results: [JSON]?
        var segments: [Int]?
        var error: ExpectedError?
        var attempts: Int?
        var delays: [JSON]?
        var request: [String: JSON]?
    }

    var name: String
    var connect: String?
    var env: [String: String]?
    var client: Client
    var method: String?
    var text: String
    var `repeat`: [Run]?
    var expect: Expect

    var testDescription: String { name }

    /// The case's text: its `text`, then each of its `repeat` runs.
    var wholeText: String {
        (`repeat` ?? []).reduce(text) { $0 + String(repeating: $1.unit, count: $1.times) }
    }
}

let conformanceFile: ConformanceFile = {
    // #filePath is .../clients/swift/Tests/DetoxifyShTests/ConformanceTests.swift.
    let clients = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let data = try! Data(contentsOf: clients.appendingPathComponent("conformance/cases.json"))
    return try! JSONDecoder().decode(ConformanceFile.self, from: data)
}()

let conformanceServer = ProcessInfo.processInfo.environment["DETOXIFY_CONFORMANCE_URL"]
    .flatMap { $0.isEmpty ? nil : $0 }

private let kinds: [String: DetoxifyError.Kind] = [
    "InvalidRequestError": .invalidRequest,
    "AuthenticationError": .authentication,
    "QuotaExceededError": .quotaExceeded,
    "AccountSuspendedError": .accountSuspended,
    "RateLimitError": .rateLimit,
    "ServiceUnavailableError": .serviceUnavailable,
    "NetworkError": .network,
    "DetoxifyError": .other,
]

private struct Recorded: Decodable {
    var method: String
    var path: String
    var headers: [String: String]
    var body: String
}

@Test func carriesTheAPIsLongestText() {
    #expect(DetoxifyClient.maxTextLength == conformanceFile.maxTextLength)
}

extension UsesEnvironment {
    @Suite(
        "conformance",
        .enabled(
            if: conformanceServer != nil,
            "set DETOXIFY_CONFORMANCE_URL to run the conformance cases")
    )
    struct Conformance {
        @Test("case", arguments: conformanceFile.cases)
        func play(_ entry: ConformanceCase) async throws {
            let server = try #require(conformanceServer)
            let requestsURL = URL(string: "\(server)/_requests/\(entry.name)")!
            var clear = URLRequest(url: requestsURL)
            clear.httpMethod = "DELETE"
            _ = try await URLSession.shared.data(for: clear)

            let baseURL =
                entry.connect == "refused"
                ? URL(string: "http://127.0.0.1:\(try closedPort())")!
                : URL(string: "\(server)/case/\(entry.name)")!
            let delays = Locked<[Double]>([])
            let sleep: @Sendable (Duration) async throws -> Void = { duration in
                delays.withValue { $0.append(duration.timeInterval) }
            }
            let timeout = Duration.milliseconds(entry.client.timeoutMs ?? 30_000)
            let maxRetries = entry.client.maxRetries ?? 2
            let split = entry.client.splitLongTexts ?? true
            let text = entry.wholeText
            let bySegment = entry.method == "analyzeSegments"

            let outcome: Result<[AnalyzeResult], any Error> = await withEnvironmentKey(
                entry.env?["DETOXIFY_API_KEY"]
            ) {
                // Omitting the key, rather than passing nil, is what reads the environment.
                let client =
                    if let apiKey = entry.client.apiKey {
                        DetoxifyClient(
                            apiKey: apiKey, baseURL: baseURL, timeout: timeout,
                            maxRetries: maxRetries,
                            cache: nil, splitLongTexts: split, session: .shared, sleep: sleep,
                            now: monotonicNow)
                    } else {
                        DetoxifyClient(
                            baseURL: baseURL, timeout: timeout, maxRetries: maxRetries,
                            cache: nil, splitLongTexts: split, session: .shared, sleep: sleep,
                            now: monotonicNow)
                    }
                do {
                    return .success(
                        bySegment
                            ? try await client.analyzeSegments(text)
                            : [try await client.analyze(text)])
                } catch {
                    return .failure(error)
                }
            }

            switch (outcome, entry.expect.error) {
            case (.success(let results), nil):
                if bySegment {
                    #expect(try JSON.from(results) == entry.expect.results.map(JSON.array))
                } else {
                    #expect(try JSON.from(results[0]) == entry.expect.result)
                }
            case (.failure(let thrown), let expected?):
                let error = try #require(thrown as? DetoxifyError, "threw \(thrown)")
                #expect(error.kind == kinds[expected.class])
                #expect(error.code == expected.code)
                #expect(error.status == expected.status)
                if let message = expected.message { #expect(error.message == message) }
                #expect(error.helpURL?.absoluteString == expected.helpUrl)
                #expect(error.retryAfter == expected.retryAfter.map { .seconds($0) })
                let details: JSON =
                    error.details.map { list in
                        .array(
                            list.map {
                                .object(["path": .string($0.path), "message": .string($0.message)])
                            })
                    } ?? .null
                #expect(details == expected.details)

                var dumped = ""
                dump(error, to: &dumped)
                for form in [
                    "\(error)", String(reflecting: error), error.localizedDescription, dumped,
                ] {
                    #expect(!form.contains(conformanceFile.apiKey), "the key is in: \(form)")
                }
            case (.success(let result), let expected?):
                Issue.record("expected \(expected.class), got \(result)")
            case (.failure(let error), nil):
                Issue.record("expected a result, got \(error)")
            }

            let planned = entry.expect.delays ?? []
            let observed: [JSON] = delays.current.enumerated().map { retry, seconds in
                let low = 0.25 * pow(2, Double(retry))
                if retry < planned.count, planned[retry] == .string("backoff"), seconds >= low,
                    seconds <= 3 * low
                {
                    return .string("backoff")
                }
                return .number(seconds)
            }
            #expect(observed == planned)

            let (data, _) = try await URLSession.shared.data(from: requestsURL)
            let requests = try JSONDecoder().decode([Recorded].self, from: data)
            if let attempts = entry.expect.attempts { #expect(requests.count == attempts) }
            if let authorization = entry.expect.request?["authorization"] {
                let sent = requests.first?.headers["authorization"]
                #expect(sent.map(JSON.string) ?? .null == authorization)
            }
            let userAgent = try Regex(conformanceFile.userAgent)
            var sent: [String] = []
            for request in requests {
                #expect(request.method == "POST")
                #expect(request.path == "/v1/analyze")
                #expect(request.headers["content-type"]?.hasPrefix("application/json") == true)
                let agent = request.headers["user-agent"] ?? ""
                #expect(agent.wholeMatch(of: userAgent) != nil, "user-agent: \(agent)")
                let body = try JSONDecoder().decode(JSON.self, from: Data(request.body.utf8))
                guard case .object(let fields) = body, case .string(let segment)? = fields["text"]
                else {
                    Issue.record("the body is not {text}: \(request.body.prefix(200))")
                    continue
                }
                #expect(Array(fields.keys) == ["text"])
                sent.append(segment)
            }
            // By code units, because Strings that differ only in normalization are equal.
            if let segments = entry.expect.segments {
                #expect(sent.map(\.utf16.count) == segments)
                #expect(text.utf16.starts(with: sent.joined().utf16))
            } else {
                for segment in sent { #expect(Array(segment.utf16) == Array(text.utf16)) }
            }
        }
    }
}

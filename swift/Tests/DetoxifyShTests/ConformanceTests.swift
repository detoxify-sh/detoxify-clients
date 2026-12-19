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
//
// This client is made without throwing, and a setup it refuses is thrown by the call, which
// the rules count as the case's outcome just the same.

struct ConformanceFile: Decodable {
    var apiKey: String
    var userAgent: String
    var maxTextLength: Int
    var maxTextLengths: [String: Int]
    var cases: [ConformanceCase]
}

struct ConformanceCase: Decodable, Sendable, CustomTestStringConvertible {
    struct Client: Decodable, Sendable {
        var apiKey: String?
        var maxRetries: Int?
        var timeoutMs: Int?
        var splitLongTexts: Bool?
        var mode: String?
        var publishableKey: String?
        var publishableKeys: [String]?
        var deviceKey: Bool?
        var model: String?
    }

    /// The options of the one call.
    struct Call: Decodable, Sendable {
        var model: String?
    }

    struct Params: Decodable, Sendable {
        var expiresIn: Int?
        var allowedOrigins: [String]?
        var deviceKey: String?
        var maxUnits: Int?
        var label: String?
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
        var publishableKey: JSON?
        var submission: JSON?
        var submissions: [JSON]?
        var asyncResult: JSON?
        var keyFetches: Int?
        var authorizations: [String]?
        var deviceProofs: Int?
        var segments: [Int]?
        var models: [String?]?
        var error: ExpectedError?
        var attempts: Int?
        var delays: [JSON]?
        var request: [String: JSON]?
    }

    var name: String
    var connect: String?
    var env: [String: String]?
    var requires: [String]?
    var client: Client
    var call: Call?
    var method: String?
    var params: Params?
    var text: String?
    /// For submit and submitLarge.
    var environment: String?
    /// For getResult and waitForResult.
    var id: String?
    var waitTimeoutMs: Int?
    var `repeat`: [Run]?
    var expect: Expect

    var testDescription: String { name }

    /// The case's text: its `text`, then each of its `repeat` runs.
    var wholeText: String {
        (`repeat` ?? []).reduce(text ?? "") { $0 + String(repeating: $1.unit, count: $1.times) }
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
    "PermissionDeniedError": .permissionDenied,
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
    var deviceProof: DeviceProof?

    /// What the server made of a request's DPoP header.
    struct DeviceProof: Decodable {
        var valid: Bool
        var problem: String?
        var thumbprint: String?
        var jti: String?
    }
}

/// What this client can do beyond the common surface (a case's `requires`).
#if canImport(CryptoKit)
    private let supported: Set<String> = ["deviceProof"]
#else
    // Without CryptoKit a device key is the caller's own key and signature, so there is
    // none to make here.
    private let supported: Set<String> = []
#endif

private func json(_ strings: [String]?) -> JSON {
    strings.map { .array($0.map(JSON.string)) } ?? .null
}

/// A minted key under the names the cases use, null where it has nothing.
private func json(_ key: PublishableKey) -> JSON {
    .object([
        "id": .string(key.id),
        "key": .string(key.key),
        "expiresAt": .string(key.expiresAt),
        "allowedOrigins": json(key.allowedOrigins),
        "deviceKey": key.deviceKey.map(JSON.string) ?? .null,
        "maxUnits": key.maxUnits.map { .number(Double($0)) } ?? .null,
        "label": key.label.map(JSON.string) ?? .null,
    ])
}

/// A result as the cases state it: {id, status}, with result when completed and error when
/// failed.
private func json(_ result: AsyncResult) throws -> JSON {
    switch result {
    case .pending(let id):
        .object(["id": .string(id), "status": .string("pending")])
    case .completed(let id, let result):
        .object([
            "id": .string(id), "status": .string("completed"), "result": try JSON.from(result),
        ])
    case .failed(let id, let code, let message):
        .object([
            "id": .string(id), "status": .string("failed"),
            "error": .object(["code": .string(code), "message": .string(message)]),
        ])
    }
}

@Test func carriesTheAPIsLongestText() {
    #expect(DetoxifyClient.maxTextLength == conformanceFile.maxTextLength)
    #expect(DetoxifyClient.maxTextLengths == conformanceFile.maxTextLengths)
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
            guard Set(entry.requires ?? []).isSubset(of: supported) else { return }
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
            let minting = entry.method == "createPublishableKey"
            let submitting = entry.method == "submit" || entry.method == "submitLarge"
            let fetching = entry.method == "getResult" || entry.method == "waitForResult"
            // A case without a mode means server mode, except one that gives a publishable key:
            // there the mode is left unsaid, for the client to work out.
            let givesPublishableKey =
                entry.client.publishableKey != nil || entry.client.publishableKeys != nil
            let mode: Mode? =
                switch entry.client.mode {
                case "client": .client
                case "server": .server
                default: givesPublishableKey ? nil : .server
                }
            // The app's own helper, as an app would make one.
            #if canImport(CryptoKit)
                let deviceKey = entry.client.deviceKey == true ? DeviceKey() : nil
            #else
                let deviceKey: DeviceKey? = nil
            #endif
            let keyFetches = Locked(0)
            let keys = entry.client.publishableKeys
            let provider: PublishableKeyProvider? =
                if let keys {
                    { @Sendable in
                        let fetch = keyFetches.withValue { count in
                            count += 1
                            return count
                        }
                        return keys[min(fetch, keys.count) - 1]
                    }
                } else {
                    nil
                }

            // Each result is reduced to the JSON the case states it in.
            let outcome: Result<JSON, any Error> = await withEnvironmentKey(
                entry.env?["DETOXIFY_API_KEY"]
            ) {
                // Omitting the key, rather than passing nil, is what reads the environment, and
                // only a client in server mode does: a case in client mode checks it is not read.
                let client = DetoxifyClient(
                    mode: mode,
                    apiKey: entry.client.apiKey == nil
                        ? .environment : .given(entry.client.apiKey),
                    publishableKey: entry.client.publishableKey,
                    publishableKeyProvider: provider, deviceKey: deviceKey,
                    model: entry.client.model, baseURL: baseURL, timeout: timeout,
                    maxRetries: maxRetries,
                    cache: nil, splitLongTexts: split, session: .shared, sleep: sleep,
                    now: monotonicNow)
                do {
                    if minting {
                        let params = entry.params
                        return .success(
                            json(
                                try await client.createPublishableKey(
                                    expiresIn: params?.expiresIn.map { .seconds($0) },
                                    allowedOrigins: params?.allowedOrigins,
                                    deviceKey: params?.deviceKey,
                                    maxUnits: params?.maxUnits,
                                    label: params?.label)))
                    }
                    let model = entry.call?.model
                    switch entry.method {
                    case "submit":
                        return .success(
                            try JSON.from(
                                try await client.submit(
                                    text, environment: entry.environment ?? "", model: model)))
                    case "submitLarge":
                        return .success(
                            try JSON.from(
                                try await client.submitLarge(
                                    text, environment: entry.environment ?? "", model: model)))
                    case "getResult":
                        return .success(try json(try await client.getResult(entry.id ?? "")))
                    case "waitForResult":
                        let id = entry.id ?? ""
                        // A case without a timeout checks the client's own default.
                        if let timeout = entry.waitTimeoutMs {
                            return .success(
                                try json(
                                    try await client.waitForResult(
                                        id, timeout: .milliseconds(timeout))))
                        }
                        return .success(try json(try await client.waitForResult(id)))
                    default:
                        break
                    }
                    return .success(
                        bySegment
                            ? try JSON.from(try await client.analyzeSegments(text, model: model))
                            : try JSON.from(try await client.analyze(text, model: model)))
                } catch {
                    return .failure(error)
                }
            }
            let secrets =
                [conformanceFile.apiKey] + [entry.client.publishableKey].compactMap { $0 }
                + (entry.client.publishableKeys ?? [])

            switch (outcome, entry.expect.error) {
            case (.success(let result), nil):
                let lists = entry.expect.results ?? entry.expect.submissions
                let one: JSON? =
                    entry.expect.publishableKey ?? entry.expect.submission
                    ?? entry.expect.asyncResult ?? entry.expect.result
                #expect(result == lists.map(JSON.array) ?? one)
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
                    for secret in secrets {
                        #expect(!form.contains(secret), "a key is in: \(form)")
                    }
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
            if let fetches = entry.expect.keyFetches { #expect(keyFetches.current == fetches) }
            if let authorizations = entry.expect.authorizations {
                #expect(requests.map { $0.headers["authorization"] } == authorizations)
            }
            if let proofs = entry.expect.deviceProofs {
                #expect(requests.count == proofs)
                for request in requests {
                    let proof = try #require(request.deviceProof, "a request has no DPoP header")
                    #expect(proof.valid, "the proof is not valid: \(proof.problem ?? "")")
                    #expect(proof.thumbprint == deviceKey?.thumbprint)
                }
                #expect(Set(requests.compactMap { $0.deviceProof?.jti }).count == proofs)
            } else {
                #expect(requests.allSatisfy { $0.headers["dpop"] == nil })
            }

            let userAgent = try Regex(conformanceFile.userAgent)
            var sent: [String] = []
            var models: [String?] = []
            // The model in force: the call's, else the client's, else none, and then none is
            // sent.
            let model = entry.call?.model ?? entry.client.model
            if fetching {
                // A GET for the id as one segment of the path, with the key, and nothing in a
                // body.
                let path: JSON =
                    entry.expect.request?["path"] ?? .string("/v1/results/\(entry.id ?? "")")
                for request in requests {
                    #expect(request.method == "GET")
                    #expect(JSON.string(request.path) == path)
                    #expect(request.body == "")
                    #expect(request.headers["content-type"] == nil)
                    let agent = request.headers["user-agent"] ?? ""
                    #expect(agent.wholeMatch(of: userAgent) != nil, "user-agent: \(agent)")
                }
                return
            }
            var first = true
            for request in requests {
                #expect(request.method == "POST")
                #expect(request.path == (minting ? "/v1/publishable-keys" : "/v1/analyze"))
                #expect(request.headers["content-type"]?.hasPrefix("application/json") == true)
                let agent = request.headers["user-agent"] ?? ""
                #expect(agent.wholeMatch(of: userAgent) != nil, "user-agent: \(agent)")
                let body = try JSONDecoder().decode(JSON.self, from: Data(request.body.utf8))
                if minting {
                    #expect(body == entry.expect.request?["body"] ?? .object([:]))
                    continue
                }
                guard case .object(let fields) = body, case .string(let segment)? = fields["text"]
                else {
                    Issue.record("the body is not {text}: \(request.body.prefix(200))")
                    continue
                }
                if first, let expected = entry.expect.request?["body"] { #expect(body == expected) }
                first = false
                #expect(
                    Set(fields.keys)
                        == Set(
                            ["text"] + (model == nil ? [] : ["model"])
                                + (submitting ? ["environment"] : [])))
                // An environment is sent by submit, the one the call named, and by nothing
                // else.
                let environment = submitting ? entry.environment.map(JSON.string) : nil
                #expect(fields["environment"] == environment)
                sent.append(segment)
                switch fields["model"] {
                case nil: models.append(nil)
                case .string(let named)?: models.append(named)
                case let other?: Issue.record("the body's model is not a string: \(other)")
                }
            }
            if minting { return }
            #expect(models == entry.expect.models ?? requests.map { _ in model })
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

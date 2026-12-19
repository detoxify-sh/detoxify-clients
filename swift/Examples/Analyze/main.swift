// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client. Run from the repository's root with
// `swift run DetoxifyAnalyzeExample`.
// With DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs
// a paid plan) and the result waited for, in place of a call that waits.
import DetoxifySh
import Foundation

let environment = ProcessInfo.processInfo.environment
let baseURL = environment["DETOXIFY_BASE_URL"].flatMap { $0.isEmpty ? nil : URL(string: $0) }
let detoxify = DetoxifyClient(baseURL: baseURL ?? DetoxifyClient.defaultBaseURL)

/// The other clients' class name for a kind, so every example reports errors alike.
func className(_ kind: DetoxifyError.Kind) -> String {
    switch kind {
    case .invalidRequest: "InvalidRequestError"
    case .authentication: "AuthenticationError"
    case .permissionDenied: "PermissionDeniedError"
    case .quotaExceeded: "QuotaExceededError"
    case .accountSuspended: "AccountSuspendedError"
    case .rateLimit: "RateLimitError"
    case .serviceUnavailable: "ServiceUnavailableError"
    case .network: "NetworkError"
    case .other: "DetoxifyError"
    }
}

/// What failed, with nulls written out as the other clients' examples write them.
struct Failure: Encodable {
    var `class`: String
    var code: String?
    var status: Int?

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(false, forKey: .ok)
        try container.encode(`class`, forKey: .class)
        try container.encode(code, forKey: .code)
        try container.encode(status, forKey: .status)
    }

    enum CodingKeys: String, CodingKey { case ok, `class`, code, status }
}

struct Success: Encodable {
    var ok = true
    /// The result's id, when the text was submitted; left out otherwise.
    var id: String?
    var model: String
    var scores: Scores  // encodes with the API's snake_case names
}

/// A submitted text that could not be scored: a failed result is returned, not thrown.
struct Failed: Encodable {
    var ok = false
    var id: String
    var `class` = "DetoxifyError"
    var code: String
    var status: Int?

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ok, forKey: .ok)
        try container.encode(id, forKey: .id)
        try container.encode(`class`, forKey: .class)
        try container.encode(code, forKey: .code)
        try container.encode(status, forKey: .status)
    }

    enum CodingKeys: String, CodingKey { case ok, id, `class`, code, status }
}

func line(_ value: some Encodable) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try! encoder.encode(value), as: UTF8.self))
}

let text = environment["DETOXIFY_TEXT"] ?? "hello"
let webhooks = environment["DETOXIFY_EXAMPLE_ENVIRONMENT"].flatMap { $0.isEmpty ? nil : $0 }

do {
    if let webhooks {
        let id = try await detoxify.submit(text, environment: webhooks).id
        switch try await detoxify.waitForResult(id) {
        case .completed(_, let result):
            line(Success(id: id, model: result.model, scores: result.scores))
        case .failed(_, let code, _):
            line(Failed(id: id, code: code))
        case .pending:
            // waitForResult never returns one: it throws `wait_timeout` instead.
            break
        }
    } else {
        let result = try await detoxify.analyze(text)
        line(Success(model: result.model, scores: result.scores))
    }
} catch let error as DetoxifyError {
    line(Failure(class: className(error.kind), code: error.code, status: error.status))
}

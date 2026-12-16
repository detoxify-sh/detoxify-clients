// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
// DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client. Run from the repository's root with
// `swift run DetoxifyAnalyzeExample`.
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
    var model: String
    var scores: Scores  // encodes with the API's snake_case names
}

func line(_ value: some Encodable) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try! encoder.encode(value), as: UTF8.self))
}

do {
    let result = try await detoxify.analyze(environment["DETOXIFY_TEXT"] ?? "hello")
    line(Success(model: result.model, scores: result.scores))
} catch let error as DetoxifyError {
    line(Failure(class: className(error.kind), code: error.code, status: error.status))
}

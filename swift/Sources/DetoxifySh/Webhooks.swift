import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#endif

// What an asynchronous call needs that is not a request: the id a text's result has, and
// checking that a webhook delivery is genuine. Neither needs a client, a key or a mode, so
// both are static functions of `DetoxifyClient`, and work on every platform: where there is
// no CryptoKit (Linux) the hash and the HMAC are the plain Swift ones here.

/// What a delivery says happened: a result is ready, or the call could not be scored.
public struct WebhookEvent: Sendable, Hashable {
    /// Why a call could not be scored: one of the API's error codes, and its meaning.
    public struct Failure: Sendable, Hashable {
        public var code: String
        public var message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }
    }

    /// This delivery's id, the same on every retry: drop one you have already handled.
    public var id: String
    /// `analysis.completed` or `analysis.failed`; or a type newer than this client, as sent.
    public var type: String
    /// When the result was ready, ISO 8601.
    public var created: String
    /// The environment the call named.
    public var environment: String
    /// The id the call was answered with (`Submission.id`).
    public var resultID: String
    /// The scores, on `analysis.completed`: what `analyze` would have answered.
    public var result: AnalyzeResult?
    /// Why, on `analysis.failed`.
    public var error: Failure?

    public init(
        id: String,
        type: String,
        created: String,
        environment: String,
        resultID: String,
        result: AnalyzeResult? = nil,
        error: Failure? = nil
    ) {
        self.id = id
        self.type = type
        self.created = created
        self.environment = environment
        self.resultID = resultID
        self.result = result
        self.error = error
    }
}

extension DetoxifyClient {
    /// How far a delivery's timestamp may be from now unless told otherwise.
    public static let defaultWebhookTolerance = Duration.seconds(300)

    /// The id the result of scoring `text` with `model` has: what `submit` answers with for
    /// them, computed here without a request. With it you can tell which text a webhook's
    /// delivery is about without keeping the ids you were given.
    ///
    /// It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API
    /// cleans it. No model named is the default model (`original`).
    public static func resultID(for text: String, model: String? = nil) -> String {
        hex(sha256(Data("\(model ?? defaultModel)\0\(cleaned(text))".utf8)))
    }

    /// Checks that a request to your webhook came from us, and returns what it says.
    ///
    /// - Parameters:
    ///   - secret: The webhook's secret (`whsec_…`), as the console showed it.
    ///   - headers: The request's headers. Their names are matched whatever their case.
    ///   - body: The request's body exactly as it arrived, before any JSON parsing: a body
    ///     parsed and written out again is not the body that was signed.
    ///   - tolerance: How far the delivery's timestamp may be from now. Default 300 seconds.
    ///   - now: The present time. For tests; the default is the clock.
    /// - Throws: A `DetoxifyError` with code `invalid_webhook` if the signature is not ours,
    ///   the delivery is older than the tolerance (someone sending an old one again), or the
    ///   body is not an event. Answer those with a 400, and anything this returns with a 2xx.
    ///   With code `invalid_configuration` if `secret` is empty.
    public static func verifyWebhook(
        secret: String,
        headers: [String: String],
        body: Data,
        tolerance: Duration = DetoxifyClient.defaultWebhookTolerance,
        now: Date = Date()
    ) throws -> WebhookEvent {
        guard !secret.isEmpty else {
            throw DetoxifyError.configuration(
                "verifyWebhook needs the webhook's secret (whsec_…).")
        }

        func header(_ name: String) -> String? {
            // The first in the names' own order, so two that differ only in case always
            // give the same one.
            headers.filter { $0.key.lowercased() == name }.min { $0.key < $1.key }?.value
        }
        guard
            let id = header("webhook-id"), let timestamp = header("webhook-timestamp"),
            let signature = header("webhook-signature")
        else {
            throw DetoxifyError.invalidWebhook(
                "a webhook-id, webhook-timestamp or webhook-signature header is missing")
        }

        // Decimal digits only: no sign, no space, and none of the other digits Unicode has.
        guard
            !timestamp.isEmpty, timestamp.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
            let sent = Double(timestamp)
        else {
            throw DetoxifyError.invalidWebhook("its timestamp is not a whole number")
        }
        guard abs(now.timeIntervalSince1970.rounded(.down) - sent) <= tolerance.timeInterval
        else {
            throw DetoxifyError.invalidWebhook("its timestamp is too far from now")
        }

        let signed = Data("\(id).\(timestamp).".utf8) + body
        let expected = Array("v1=\(hex(hmacSHA256(key: Data(secret.utf8), message: signed)))".utf8)
        var genuine = false
        var versioned = false
        // Every entry is compared, and each in full whatever differs, so the time taken says
        // nothing of which entry matched or where one differed.
        for entry in signature.split(separator: " ") where entry.hasPrefix("v1=") {
            versioned = true
            if constantTimeEquals(Array(entry.utf8), expected) { genuine = true }
        }
        guard versioned else {
            throw DetoxifyError.invalidWebhook("its signature header has no v1 signature")
        }
        guard genuine else { throw DetoxifyError.invalidWebhook("its signature does not match") }

        guard let event = try? JSONDecoder().decode(EventBody.self, from: body) else {
            throw DetoxifyError.invalidWebhook("its body is not an event")
        }
        return event.event
    }

    /// Checks that a request to your webhook came from us, with its body as the string it
    /// arrived as: its UTF-8 bytes are what was signed. Otherwise as
    /// `verifyWebhook(secret:headers:body:tolerance:now:)` with the body's bytes.
    public static func verifyWebhook(
        secret: String,
        headers: [String: String],
        body: String,
        tolerance: Duration = DetoxifyClient.defaultWebhookTolerance,
        now: Date = Date()
    ) throws -> WebhookEvent {
        try verifyWebhook(
            secret: secret, headers: headers, body: Data(body.utf8), tolerance: tolerance,
            now: now)
    }
}

extension DetoxifyError {
    /// A delivery that is not genuine. `message` is our own words only: never the secret,
    /// and never the signature that was expected.
    static func invalidWebhook(_ message: String) -> DetoxifyError {
        DetoxifyError(
            kind: .other, code: "invalid_webhook", status: nil,
            message: "This is not a genuine webhook delivery: \(message).")
    }
}

/// A delivery's body. Only the five strings must be there; a result or an error that is not
/// one is left out, not refused.
private struct EventBody: Decodable {
    var event: WebhookEvent

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        event = WebhookEvent(
            id: try container.decode(String.self, forKey: .id),
            type: try container.decode(String.self, forKey: .type),
            created: try container.decode(String.self, forKey: .created),
            environment: try container.decode(String.self, forKey: .environment),
            resultID: try container.decode(String.self, forKey: .resultID),
            result: try? container.decode(AnalyzeResult.self, forKey: .result),
            error: (try? container.decode(FailureBody.self, forKey: .error)).map {
                WebhookEvent.Failure(code: $0.code, message: $0.message)
            })
    }

    enum CodingKeys: String, CodingKey {
        case id, type, created, environment, result, error
        case resultID = "result_id"
    }
}

/// Why a call could not be scored, as the API writes it.
struct FailureBody: Decodable {
    var code: String
    var message: String
}

/// The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
/// here and not left to `Character.isWhitespace` or `CharacterSet`, so that it is the same
/// list every client carries.
private let whitespace: Set<UInt32> = [
    0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004,
    0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
    0xFEFF,
]

/// A text as the API cleans it before it measures, scores or names it: no whitespace at
/// either end, and each run of whitespace inside as one space.
func cleaned(_ text: String) -> String {
    // By Unicode scalar, never by `Character`: a line feed after a carriage return, or an
    // accent after a space, is part of one `Character` and would be missed or taken along.
    var out = String.UnicodeScalarView()
    var pending = false
    for scalar in text.unicodeScalars {
        if whitespace.contains(scalar.value) {
            pending = !out.isEmpty
        } else {
            if pending { out.append(" ") }
            out.append(scalar)
            pending = false
        }
    }
    return String(out)
}

/// Lower-case hex, two digits a byte.
func hex(_ data: Data) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(
        decoding: data.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0x0F)]] }, as: UTF8.self)
}

/// HMAC-SHA256, from CryptoKit where the platform has it.
func hmacSHA256(key: Data, message: Data) -> Data {
    #if canImport(CryptoKit)
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    #else
        portableHMACSHA256(key: key, message: message)
    #endif
}

/// HMAC-SHA256 (RFC 2104) in plain Swift over `portableSHA256`, for platforms without
/// CryptoKit. Compiled everywhere so the tests can check it against the shared vectors.
func portableHMACSHA256(key: Data, message: Data) -> Data {
    let block = 64
    // A key longer than a block is hashed first; a shorter one is filled out with zeros.
    var padded = [UInt8](key.count > block ? portableSHA256(key) : key)
    padded += [UInt8](repeating: 0, count: block - padded.count)
    let inner = portableSHA256(Data(padded.map { $0 ^ 0x36 }) + message)
    return portableSHA256(Data(padded.map { $0 ^ 0x5C }) + inner)
}

/// Whether two byte strings are the same, in a time that depends only on `expected`'s
/// length: every byte of it is compared whatever differs, and wherever `given` ends.
func constantTimeEquals(_ given: [UInt8], _ expected: [UInt8]) -> Bool {
    var difference = given.count ^ expected.count
    for (at, byte) in expected.enumerated() {
        difference |= Int(byte ^ (at < given.count ? given[at] : 0))
    }
    return difference == 0
}

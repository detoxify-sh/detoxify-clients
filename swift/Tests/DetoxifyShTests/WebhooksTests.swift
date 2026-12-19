import Foundation
import Testing

@testable import DetoxifySh

// `conformance/webhooks.json` is what every client must do with no request: a result's id,
// and checking a delivery. This client is checked against every vector in it, and so is the
// plain Swift HMAC that platforms without CryptoKit use, whichever one this platform picks.

struct WebhooksFile: Decodable {
    struct ResultID: Decodable, Sendable, CustomTestStringConvertible {
        var name: String
        var text: String
        var model: String?
        var id: String

        var testDescription: String { name }
    }

    struct Signature: Decodable, Sendable, CustomTestStringConvertible {
        var secret: String
        var id: String
        var timestamp: Int
        var body: String
        var signature: String

        var testDescription: String { "a secret of \(secret.utf8.count) bytes, \(signature)" }
    }

    struct Verification: Decodable, Sendable, CustomTestStringConvertible {
        var name: String
        var secret: String
        var headers: [String: String]
        var body: String
        var now: Int
        var toleranceSeconds: Int?
        var valid: Bool
        var event: JSON?

        var testDescription: String { name }
    }

    var whitespace: [UInt32]
    var resultIds: [ResultID]
    var signatures: [Signature]
    var verifications: [Verification]
}

let webhooksFile: WebhooksFile = {
    // #filePath is .../clients/swift/Tests/DetoxifyShTests/WebhooksTests.swift.
    let clients = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let data = try! Data(contentsOf: clients.appendingPathComponent("conformance/webhooks.json"))
    return try! JSONDecoder().decode(WebhooksFile.self, from: data)
}()

/// An event under the names the vectors use, with what it has not left out.
private func json(_ event: WebhookEvent) throws -> JSON {
    var fields: [String: JSON] = [
        "id": .string(event.id), "type": .string(event.type), "created": .string(event.created),
        "environment": .string(event.environment), "resultId": .string(event.resultID),
    ]
    if let result = event.result { fields["result"] = try JSON.from(result) }
    if let error = event.error {
        fields["error"] = .object(["code": .string(error.code), "message": .string(error.message)])
    }
    return .object(fields)
}

@Suite struct WebhooksTests {
    @Test("resultID", arguments: webhooksFile.resultIds)
    func namesAResultAsTheVectorsDo(_ vector: WebhooksFile.ResultID) {
        #expect(DetoxifyClient.resultID(for: vector.text, model: vector.model) == vector.id)
        // And with the hash platforms without CryptoKit use.
        let named = "\(vector.model ?? "original")\0\(cleaned(vector.text))"
        #expect(hex(portableSHA256(Data(named.utf8))) == vector.id)
    }

    @Test func cleansExactlyTheWhitespaceTheAPIDoes() {
        #expect(webhooksFile.whitespace.count == 25)
        for value in webhooksFile.whitespace {
            let space = String(Unicode.Scalar(value)!)
            #expect(cleaned("\(space)a\(space)\(space)b\(space)") == "a b", "U+\(value)")
        }
        // Whitespace to Swift, or to Unicode, and not to the API.
        for other in ["\u{200B}", "\u{85}", "\u{180E}", "\u{1C}", "\u{1F}"] {
            #expect(cleaned("\(other)a\(other)") == "\(other)a\(other)")
        }
        // A line feed after a carriage return is one Character, and two code points.
        #expect(cleaned("a\r\nb\r\n") == "a b")
        // An accent after a space stays, and the space goes.
        #expect(cleaned(" \u{301}a") == "\u{301}a")
        #expect(cleaned("") == "")
        #expect(cleaned(" \t\n") == "")
    }

    @Test("signature", arguments: webhooksFile.signatures)
    func signsAsTheVectorsDo(_ vector: WebhooksFile.Signature) throws {
        let key = Data(vector.secret.utf8)
        let message = Data("\(vector.id).\(vector.timestamp).\(vector.body)".utf8)
        #expect("v1=\(hex(portableHMACSHA256(key: key, message: message)))" == vector.signature)
        #expect("v1=\(hex(hmacSHA256(key: key, message: message)))" == vector.signature)

        // Genuine: whether it is also an event is the body's affair.
        let error = thrownErrorNow {
            try DetoxifyClient.verifyWebhook(
                secret: vector.secret,
                headers: [
                    "webhook-id": vector.id, "webhook-timestamp": "\(vector.timestamp)",
                    "webhook-signature": vector.signature,
                ],
                body: vector.body, now: Date(timeIntervalSince1970: Double(vector.timestamp)))
        }
        if let error { #expect(error.message.contains("is not an event")) }
    }

    @Test func signsWithAKeyOfAnyLengthAsThePlatformDoes() {
        // Around a block (64 bytes), past which a key is hashed first.
        for length in [0, 1, 63, 64, 65, 128, 200] {
            let key = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) })
            for size in [0, 1, 55, 64, 1000] {
                let message = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
                #expect(
                    portableHMACSHA256(key: key, message: message)
                        == hmacSHA256(key: key, message: message))
            }
        }
        // RFC 4231's second test case.
        #expect(
            hex(
                portableHMACSHA256(
                    key: Data("Jefe".utf8), message: Data("what do ya want for nothing?".utf8)))
                == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
    }

    @Test func comparesWholeStringsOnly() {
        #expect(constantTimeEquals(Array("v1=ab".utf8), Array("v1=ab".utf8)))
        #expect(!constantTimeEquals(Array("v1=a".utf8), Array("v1=ab".utf8)))
        #expect(!constantTimeEquals(Array("v1=abc".utf8), Array("v1=ab".utf8)))
        #expect(!constantTimeEquals(Array("v1=aB".utf8), Array("v1=ab".utf8)))
        #expect(!constantTimeEquals([], Array("v1=ab".utf8)))
        #expect(constantTimeEquals([], []))
    }

    @Test("verifyWebhook", arguments: webhooksFile.verifications)
    func checksADeliveryAsTheVectorsDo(_ vector: WebhooksFile.Verification) throws {
        let now = Date(timeIntervalSince1970: Double(vector.now))
        let outcome = Result {
            try vector.toleranceSeconds.map {
                try DetoxifyClient.verifyWebhook(
                    secret: vector.secret, headers: vector.headers, body: vector.body,
                    tolerance: .seconds($0), now: now)
            }
                ?? DetoxifyClient.verifyWebhook(
                    secret: vector.secret, headers: vector.headers, body: vector.body, now: now)
        }
        switch outcome {
        case .success(let event):
            #expect(vector.valid, "accepted: \(event)")
            #expect(try json(event) == vector.event)
        case .failure(let thrown):
            #expect(!vector.valid, "refused: \(thrown)")
            let error = try #require(thrown as? DetoxifyError)
            #expect(error.kind == .other)
            #expect(error.code == "invalid_webhook")
            #expect(error.status == nil)
            // Nothing an attacker could use, or a log should not hold.
            let expected = hex(
                hmacSHA256(
                    key: Data(vector.secret.utf8),
                    message: Data(
                        """
                        \(vector.headers["webhook-id"] ?? "").\
                        \(vector.headers["webhook-timestamp"] ?? "").\(vector.body)
                        """.utf8)))
            for form in [error.message, "\(error)", error.localizedDescription] {
                #expect(!form.contains(vector.secret))
                #expect(!form.contains(expected))
            }
        }
    }

    @Test func takesTheBodyAsBytesToo() throws {
        let vector = try #require(webhooksFile.verifications.first)
        let now = Date(timeIntervalSince1970: Double(vector.now))
        let event = try DetoxifyClient.verifyWebhook(
            secret: vector.secret, headers: vector.headers, body: Data(vector.body.utf8), now: now)
        #expect(try json(event) == vector.event)
        #expect(event.result?.scores.toxicity == 0.0007)
        #expect(
            event
                == (try DetoxifyClient.verifyWebhook(
                    secret: vector.secret, headers: vector.headers, body: vector.body, now: now)))

        // Bytes that are not UTF-8 are signed as they are, and are then not an event.
        let bytes = Data([0xFF, 0xFE, 0x00])
        let timestamp = "\(vector.now)"
        let signature = hex(
            hmacSHA256(
                key: Data(vector.secret.utf8), message: Data("id.\(timestamp).".utf8) + bytes))
        let error = thrownErrorNow {
            try DetoxifyClient.verifyWebhook(
                secret: vector.secret,
                headers: [
                    "webhook-id": "id", "webhook-timestamp": timestamp,
                    "webhook-signature": "v1=\(signature)",
                ], body: bytes, now: now)
        }
        #expect(error?.message.contains("is not an event") == true)
    }

    @Test func usesTheClockWhenNotToldTheTimeSoAnOldDeliveryIsRefused() throws {
        let vector = try #require(webhooksFile.verifications.first)
        let error = thrownErrorNow {
            try DetoxifyClient.verifyWebhook(
                secret: vector.secret, headers: vector.headers, body: vector.body)
        }
        #expect(error?.code == "invalid_webhook")
        #expect(error?.message.contains("timestamp is too far from now") == true)

        // And one signed just now is accepted by it.
        let timestamp = "\(Int(Date().timeIntervalSince1970))"
        let signature = hex(
            hmacSHA256(
                key: Data(vector.secret.utf8),
                message: Data("id.\(timestamp).\(vector.body)".utf8)))
        let event = try DetoxifyClient.verifyWebhook(
            secret: vector.secret,
            headers: [
                "Webhook-Id": "id", "Webhook-Timestamp": timestamp,
                "Webhook-Signature": "v1=\(signature)",
            ], body: vector.body)
        #expect(try json(event) == vector.event)
    }

    @Test func refusesToCheckAnythingWithoutASecret() throws {
        let vector = try #require(webhooksFile.verifications.first)
        let error = thrownErrorNow {
            try DetoxifyClient.verifyWebhook(secret: "", headers: vector.headers, body: vector.body)
        }
        #expect(error?.code == "invalid_configuration")
    }
}

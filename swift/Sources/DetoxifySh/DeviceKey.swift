import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#endif

/// A device's key: what locks a publishable key to one device.
///
/// The device holds a P-256 private key. Its `thumbprint` goes to your server, which asks for a
/// publishable key locked to it (`createPublishableKey(deviceKey:)`). Each request the client
/// then makes carries a short proof signed with the private key (the `DPoP` header of RFC
/// 9449), so a copy of the publishable key is useless on any other device.
///
/// ```swift
/// let detoxify = DetoxifyClient(
///     publishableKey: { device in try await myServer.detoxifyKey(device: device.thumbprint) })
/// ```
///
/// A client given a function that takes the device key makes one itself, as `DeviceKey()`
/// does: it lives in memory, so the app has a new one each time it starts and asks your server
/// for a publishable key locked to that. To keep one device key for good, make it in the
/// Secure Enclave, where nothing can read it out, store its `dataRepresentation` in the
/// keychain, and give it to the client:
///
/// ```swift
/// let detoxify = DetoxifyClient(
///     publishableKey: { device in try await myServer.detoxifyKey(device: device.thumbprint) },
///     deviceKey: DeviceKey(try SecureEnclave.P256.Signing.PrivateKey()))
/// ```
public struct DeviceKey: Sendable {
    /// Signs a message with the device's private key: ECDSA over P-256 with SHA-256 (ES256).
    /// It is given the message itself, not its digest, and returns the signature either as r
    /// then s (64 bytes) or as DER, which is what `SecKeyCreateSignature` returns for
    /// `.ecdsaSignatureMessageX962SHA256`.
    public typealias Signer = @Sendable (_ message: Data) async throws -> Data

    /// What your server passes as `deviceKey` when it creates the publishable key: the RFC 7638
    /// SHA-256 thumbprint of the public key. Not a secret.
    public let thumbprint: String

    /// The public key's coordinates, base64url, as its JWK has them.
    let x: String
    let y: String
    private let signer: Signer

    /// A device key whose private key is held elsewhere: in the keychain as a `SecKey`, or
    /// anywhere else that can sign.
    ///
    /// - Parameters:
    ///   - publicKey: The P-256 public key: its 64 bytes (x then y, CryptoKit's
    ///     `rawRepresentation`), or the 65 bytes that start with 4 (`x963Representation`,
    ///     and what `SecKeyCopyExternalRepresentation` returns).
    ///   - sign: Signs a message with the matching private key (see `Signer`).
    /// - Throws: `DetoxifyError` with code `invalid_configuration` if `publicKey` is neither
    ///   form.
    public init(publicKey: Data, sign: @escaping Signer) throws {
        let bytes = [UInt8](publicKey)
        let point: ArraySlice<UInt8>
        if bytes.count == 64 {
            point = bytes[...]
        } else if bytes.count == 65, bytes[0] == 4 {
            point = bytes[1...]
        } else {
            throw DetoxifyError.configuration(
                "A device key's public key must be a P-256 point: 64 bytes (x then y), or 65 "
                    + "starting with 4.")
        }
        self.init(point: Data(point), signer: sign)
    }

    /// `point` is exactly x then y, 32 bytes each.
    private init(point: Data, signer: @escaping Signer) {
        x = point.prefix(32).base64URLEncoded
        y = point.suffix(32).base64URLEncoded
        // RFC 7638: the required members in this order, with no whitespace.
        thumbprint =
            sha256(
                Data(#"{"crv":"P-256","kty":"EC","x":"\#(x)","y":"\#(y)"}"#.utf8)
            ).base64URLEncoded
        self.signer = signer
    }

    #if canImport(CryptoKit)
        /// A new device key, held in memory for as long as this value is.
        public init() {
            self.init(P256.Signing.PrivateKey())
        }

        /// A device key from a private key you made or loaded.
        public init(_ privateKey: P256.Signing.PrivateKey) {
            self.init(point: privateKey.publicKey.rawRepresentation) { message in
                try privateKey.signature(for: message).rawRepresentation
            }
        }

        /// A device key whose private key is in the Secure Enclave and cannot be read out,
        /// even by the app that made it. Signing asks for whatever the key's access control
        /// demands (a passcode or biometrics, if you set one).
        public init(_ privateKey: SecureEnclave.P256.Signing.PrivateKey) {
            self.init(point: privateKey.publicKey.rawRepresentation) { message in
                try privateKey.signature(for: message).rawRepresentation
            }
        }
    #endif

    /// A proof that this device is making this request with this publishable key: the `DPoP`
    /// header's value. A new one for every request, a retry included.
    func proof(method: String, url: URL, publishableKey: String) async throws -> String {
        struct Header: Encodable {
            struct JWK: Encodable {
                var kty = "EC"
                var crv = "P-256"
                var x: String
                var y: String
            }
            var typ = "dpop+jwt"
            var alg = "ES256"
            var jwk: JWK
        }
        struct Payload: Encodable {
            var jti: String
            var htm: String
            var htu: String
            var iat: Int
            var ath: String
        }

        // The address without its query or fragment.
        var address = URLComponents(url: url, resolvingAgainstBaseURL: true)
        address?.query = nil
        address?.fragment = nil
        var generator = SystemRandomNumberGenerator()
        let jti = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })

        let encoder = JSONEncoder()
        let header = try encoder.encode(Header(jwk: .init(x: x, y: y)))
        let payload = try encoder.encode(
            Payload(
                jti: jti.base64URLEncoded,
                htm: method,
                htu: address?.string ?? url.absoluteString,
                iat: Int(Date().timeIntervalSince1970),
                ath: sha256(Data(publishableKey.utf8)).base64URLEncoded
            ))
        let signed = "\(header.base64URLEncoded).\(payload.base64URLEncoded)"
        let signature = try Self.rawSignature(try await signer(Data(signed.utf8)))
        return "\(signed).\(signature.base64URLEncoded)"
    }

    /// The signature as a JWS wants it: r then s, 32 bytes each. `signature` is that already,
    /// or DER (a SEQUENCE of the two INTEGERs).
    static func rawSignature(_ signature: Data) throws -> Data {
        if signature.count == 64 { return signature }
        let bytes = [UInt8](signature)
        var at = 0

        /// Reads one tag and its length; nil if it is not `tag` or runs past the end.
        func length(of tag: UInt8) -> Int? {
            guard at + 2 <= bytes.count, bytes[at] == tag else { return nil }
            var length = Int(bytes[at + 1])
            at += 2
            if length == 0x81 {
                guard at < bytes.count else { return nil }
                length = Int(bytes[at])
                at += 1
            } else if length >= 0x80 {
                return nil
            }
            return at + length <= bytes.count ? length : nil
        }

        /// Reads one INTEGER as 32 bytes: without the zero DER puts before a high bit, and
        /// with the zeros it leaves off the front.
        func integer() -> [UInt8]? {
            guard let length = length(of: 0x02) else { return nil }
            let digits = bytes[at..<at + length].drop { $0 == 0 }
            at += length
            guard digits.count <= 32 else { return nil }
            return [UInt8](repeating: 0, count: 32 - digits.count) + digits
        }

        guard let whole = length(of: 0x30), at + whole == bytes.count, let r = integer(),
            let s = integer(), at == bytes.count
        else {
            throw DetoxifyError.configuration(
                "A device key's signing function must return an ES256 signature: 64 bytes "
                    + "(r then s), or DER.")
        }
        return Data(r + s)
    }
}

extension Data {
    /// Base64url without padding, as JWTs and thumbprints are written.
    var base64URLEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// SHA-256, from CryptoKit where the platform has it.
func sha256(_ data: Data) -> Data {
    #if canImport(CryptoKit)
        Data(SHA256.hash(data: data))
    #else
        portableSHA256(data)
    #endif
}

/// SHA-256 (FIPS 180-4) in plain Swift, for platforms without CryptoKit: a device key's
/// thumbprint and its proofs need the hash, and this client takes no dependency for it.
/// Compiled everywhere so the tests can check it against the standard's examples.
func portableSHA256(_ data: Data) -> Data {
    let k: [UInt32] = [
        0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4,
        0xab1c_5ed5, 0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe,
        0x9bdc_06a7, 0xc19b_f174, 0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f,
        0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da, 0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7,
        0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967, 0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc,
        0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85, 0xa2bf_e8a1, 0xa81a_664b,
        0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070, 0x19a4_c116,
        0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
        0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7,
        0xc671_78f2,
    ]
    var h: [UInt32] = [
        0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a, 0x510e_527f, 0x9b05_688c, 0x1f83_d9ab,
        0x5be0_cd19,
    ]

    // The message, a 1 bit, zeros to 8 bytes short of a block, then its length in bits.
    var message = [UInt8](data)
    let bits = UInt64(message.count) * 8
    message.append(0x80)
    while message.count % 64 != 56 { message.append(0) }
    for shift in stride(from: 56, through: 0, by: -8) {
        message.append(UInt8(truncatingIfNeeded: bits >> UInt64(shift)))
    }

    func rotate(_ value: UInt32, _ by: UInt32) -> UInt32 { (value >> by) | (value << (32 - by)) }

    var w = [UInt32](repeating: 0, count: 64)
    for block in stride(from: 0, to: message.count, by: 64) {
        for i in 0..<16 {
            let at = block + i * 4
            w[i] =
                UInt32(message[at]) << 24 | UInt32(message[at + 1]) << 16
                | UInt32(message[at + 2]) << 8 | UInt32(message[at + 3])
        }
        for i in 16..<64 {
            let s0 = rotate(w[i - 15], 7) ^ rotate(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotate(w[i - 2], 17) ^ rotate(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var v = h
        for i in 0..<64 {
            let s1 = rotate(v[4], 6) ^ rotate(v[4], 11) ^ rotate(v[4], 25)
            let choice = (v[4] & v[5]) ^ (~v[4] & v[6])
            let t1 = v[7] &+ s1 &+ choice &+ k[i] &+ w[i]
            let s0 = rotate(v[0], 2) ^ rotate(v[0], 13) ^ rotate(v[0], 22)
            let majority = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2])
            let t2 = s0 &+ majority
            v = [t1 &+ t2, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
        }
        for i in 0..<8 { h[i] = h[i] &+ v[i] }
    }
    return Data(
        h.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (24 - 8 * UInt32($0))) }
        })
}

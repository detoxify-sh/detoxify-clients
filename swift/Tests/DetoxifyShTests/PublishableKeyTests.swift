import Foundation
import Testing

@testable import DetoxifySh

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(CryptoKit)
    import CryptoKit
#endif

/// A client in client mode for a stub host, with no real waits and no cache.
private func appClient(
    host: String,
    apiKey: String? = nil,
    publishableKey: String? = nil,
    provider: PublishableKeyProvider? = nil,
    deviceKey: DeviceKey? = nil,
    answer handler: @escaping StubProtocol.Handler = { _ in (200, [:], scoresBody()) }
) -> DetoxifyClient {
    DetoxifyClient(
        mode: .client,
        apiKey: .given(apiKey),
        publishableKey: publishableKey,
        publishableKeyProvider: provider,
        deviceKey: deviceKey,
        baseURL: URL(string: "https://\(host)")!,
        timeout: .seconds(5),
        maxRetries: 2,
        cache: nil,
        session: StubProtocol.session(host: host, handler),
        sleep: { _ in },
        now: monotonicNow
    )
}

private func authorizations(host: String) -> [String?] {
    StubProtocol.requests(host: host).map { $0.headers["Authorization"] }
}

/// The error a call throws, which must be one.
private func failure(of client: DetoxifyClient) async -> (any Error)? {
    do {
        _ = try await client.analyze("hi")
        return nil
    } catch {
        return error
    }
}

private struct ServerSaidNo: Error {}

@Suite struct ClientModeTests {
    @Test func sendsThePublishableKey() async throws {
        let client = DetoxifyClient(
            mode: .client, publishableKey: "dtxp_app",
            baseURL: URL(string: "https://pk-fixed.test")!,
            session: StubProtocol.session(host: "pk-fixed.test") { _ in (200, [:], scoresBody()) })
        #expect(client.mode == .client)
        _ = try await client.analyze("hi")
        #expect(authorizations(host: "pk-fixed.test") == ["Bearer dtxp_app"])
        #expect(StubProtocol.requests(host: "pk-fixed.test")[0].headers["DPoP"] == nil)
    }

    @Test func refusesAnAPIKeyWhereverItIsGivenAndNeverRepeatsIt() async throws {
        let clients = [
            appClient(host: "refuse-1.test", apiKey: "dtx_secret_value"),
            appClient(host: "refuse-2.test", publishableKey: "dtx_secret_value"),
            DetoxifyClient(
                apiKey: "dtxp_secret_value", baseURL: URL(string: "https://refuse-3.test")!,
                session: StubProtocol.session(host: "refuse-3.test") { _ in (200, [:], scoresBody())
                }),
        ]
        for client in clients {
            let error = try #require(await failure(of: client) as? DetoxifyError)
            #expect(error.kind == .other)
            #expect(error.code == "invalid_configuration")
            #expect(error.status == nil)
            #expect(!"\(error)".contains("secret_value"))
            #expect(!error.localizedDescription.contains("secret_value"))
        }
        for host in ["refuse-1.test", "refuse-2.test", "refuse-3.test"] {
            #expect(StubProtocol.requests(host: host).isEmpty)
        }
    }

    @Test func refusesPublishableKeysAndDeviceKeysInServerMode() async throws {
        let session = StubProtocol.session(host: "server-pk.test") { _ in (200, [:], scoresBody()) }
        let url = URL(string: "https://server-pk.test")!
        let clients = [
            DetoxifyClient(mode: .server, publishableKey: "dtxp_k", baseURL: url, session: session),
            DetoxifyClient(
                mode: .server, publishableKey: { "dtxp_k" }, baseURL: url, session: session),
            DetoxifyClient(
                mode: .server, apiKey: .given("dtx_k"), publishableKey: "dtxp_k", baseURL: url,
                timeout: .seconds(5), maxRetries: 0, cache: nil, session: session,
                sleep: { _ in }, now: monotonicNow),
            DetoxifyClient(
                mode: .server, apiKey: .given("dtx_k"), deviceKey: try testDeviceKey(),
                baseURL: url, timeout: .seconds(5), maxRetries: 0, cache: nil, session: session,
                sleep: { _ in }, now: monotonicNow),
        ]
        for client in clients {
            let error = try #require(await failure(of: client) as? DetoxifyError)
            #expect(error.code == "invalid_configuration")
            #expect(error.message.contains("client mode"))
        }
        #expect(StubProtocol.requests(host: "server-pk.test").isEmpty)
    }

    @Test func isInClientModeOnEveryPlatformWhenGivenAPublishableKey() async throws {
        let url = URL(string: "https://pk-implies.test")!
        let session = StubProtocol.session(host: "pk-implies.test") { _ in (200, [:], scoresBody())
        }
        let fixed = DetoxifyClient(publishableKey: "dtxp_fixed", baseURL: url, session: session)
        let fetched = DetoxifyClient(
            publishableKey: { "dtxp_fetched" }, baseURL: url, session: session)
        #expect(fixed.mode == .client)
        #expect(fetched.mode == .client)
        _ = try await fixed.analyze("hi")
        _ = try await fetched.analyze("hi")
        #expect(
            authorizations(host: "pk-implies.test") == ["Bearer dtxp_fixed", "Bearer dtxp_fetched"])

        // Whatever the platform's default is, and only a named mode overrides it.
        for platformDefault in [Mode.server, .client] {
            #expect(
                DetoxifyClient.mode(
                    named: nil, hasPublishableKey: true, platformDefault: platformDefault)
                    == .client)
            #expect(
                DetoxifyClient.mode(
                    named: nil, hasPublishableKey: false, platformDefault: platformDefault)
                    == platformDefault)
            for named in [Mode.server, .client] {
                for hasPublishableKey in [true, false] {
                    #expect(
                        DetoxifyClient.mode(
                            named: named, hasPublishableKey: hasPublishableKey,
                            platformDefault: platformDefault) == named)
                }
            }
        }
    }

    @Test func defaultsToServerModeOffADevice() {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
            #expect(Mode.platformDefault == .client)
        #else
            #expect(Mode.platformDefault == .server)
        #endif
    }

    @Test func cannotMint() async throws {
        let client = appClient(host: "client-mint.test", publishableKey: "dtxp_app")
        let error = await #expect(throws: DetoxifyError.self) {
            try await client.createPublishableKey()
        }
        #expect(error?.code == "invalid_configuration")
        #expect(StubProtocol.requests(host: "client-mint.test").isEmpty)
    }

    @Test func fetchesAKeyOnceForCallsMadeTogetherAndKeepsIt() async throws {
        let fetches = Locked(0)
        let client = appClient(
            host: "pk-shared.test",
            provider: {
                let fetch = fetches.withValue { count in
                    count += 1
                    return count
                }
                try await Task.sleep(for: .milliseconds(50))
                return "dtxp_\(fetch)"
            })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for text in ["a", "b", "c"] {
                group.addTask { _ = try await client.analyze(text) }
            }
            try await group.waitForAll()
        }
        _ = try await client.analyze("d")
        #expect(fetches.current == 1)
        #expect(
            authorizations(host: "pk-shared.test") == Array(repeating: "Bearer dtxp_1", count: 4))
    }

    @Test func replacesAnExpiredKeyOnceForCallsThatFindItExpiredTogether() async throws {
        let fetches = Locked(0)
        let client = appClient(
            host: "pk-expired.test",
            provider: {
                let fetch = fetches.withValue { count in
                    count += 1
                    return count
                }
                return "dtxp_\(fetch)"
            },
            answer: { request in
                request.headers["Authorization"] == "Bearer dtxp_1"
                    ? (401, [:], errorBody("publishable_key_expired")) : (200, [:], scoresBody())
            })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for text in ["a", "b", "c"] {
                group.addTask { _ = try await client.analyze(text) }
            }
            try await group.waitForAll()
        }
        #expect(fetches.current == 2)
    }

    @Test func refusesAnAPIKeyItsKeyFunctionReturnsWithoutSendingIt() async throws {
        let client = appClient(
            host: "pk-leak.test", provider: { "dtx_leaked_from_the_server" })
        let error = try #require(await failure(of: client) as? DetoxifyError)
        #expect(error.code == "invalid_configuration")
        #expect(!"\(error)".contains("leaked"))
        #expect(StubProtocol.requests(host: "pk-leak.test").isEmpty)
    }

    @Test func passesOnWhatItsKeyFunctionThrowsAndAsksAgainNextTime() async throws {
        let failing = Locked(true)
        let client = appClient(
            host: "pk-throws.test",
            provider: {
                if failing.current { throw ServerSaidNo() }
                return "dtxp_ok"
            })
        #expect(await failure(of: client) is ServerSaidNo)
        failing.withValue { $0 = false }
        _ = try await client.analyze("hi")
        #expect(authorizations(host: "pk-throws.test") == ["Bearer dtxp_ok"])
    }

    @Test func throwsAnExpiredFixedKeyAsAnAuthenticationError() async throws {
        let client = appClient(
            host: "pk-fixed-expired.test", publishableKey: "dtxp_fixed",
            answer: { _ in (401, [:], errorBody("publishable_key_expired")) })
        let error = try #require(await failure(of: client) as? DetoxifyError)
        #expect(error.kind == .authentication)
        #expect(StubProtocol.requests(host: "pk-fixed-expired.test").count == 1)
    }

    @Test func mapsTheNewCodesToTheirKinds() {
        #expect(DetoxifyError.kind(for: "publishable_key_expired") == .authentication)
        #expect(DetoxifyError.kind(for: "key_not_allowed") == .permissionDenied)
        #expect(DetoxifyError.kind(for: "publishable_key_exhausted") == .quotaExceeded)
        #expect(!DetoxifyClient.retriedCodes.contains("publishable_key_expired"))
    }
}

@Suite struct MintTests {
    @Test func sendsOnlyWhatWasAskedForUnderTheAPIsNames() async throws {
        let answer = Data(
            """
            {"id":"pk_1","publishable_key":"dtxp_minted","expires_at":"2030-01-01T00:10:00.000Z",\
            "allowed_origins":["https://app.example.com"],"device_key":null,"max_units":200,\
            "label":null}
            """.utf8)
        let client = DetoxifyClient(
            apiKey: "dtx_test", baseURL: URL(string: "https://mint.test")!,
            session: StubProtocol.session(host: "mint.test") { _ in (200, [:], answer) })
        let key = try await client.createPublishableKey(
            expiresIn: .seconds(600), allowedOrigins: ["https://app.example.com"], maxUnits: 200)
        #expect(
            key
                == PublishableKey(
                    id: "pk_1", key: "dtxp_minted", expiresAt: "2030-01-01T00:10:00.000Z",
                    allowedOrigins: ["https://app.example.com"], maxUnits: 200))

        _ = try await client.createPublishableKey()
        let requests = StubProtocol.requests(host: "mint.test")
        #expect(requests.map(\.url.path) == ["/v1/publishable-keys", "/v1/publishable-keys"])
        #expect(requests[0].headers["Authorization"] == "Bearer dtx_test")
        #expect(
            try JSONDecoder().decode(JSON.self, from: requests[0].body)
                == .object([
                    "expires_in": .number(600),
                    "allowed_origins": .array([.string("https://app.example.com")]),
                    "max_units": .number(200),
                ]))
        #expect(String(decoding: requests[1].body, as: UTF8.self) == "{}")
    }

    @Test func needsAnAPIKey() async throws {
        let client = DetoxifyClient(
            apiKey: nil, baseURL: URL(string: "https://mint-anonymous.test")!,
            session: StubProtocol.session(host: "mint-anonymous.test") { _ in (200, [:], Data()) })
        let error = await #expect(throws: DetoxifyError.self) {
            try await client.createPublishableKey()
        }
        #expect(error?.code == "invalid_configuration")
        #expect(StubProtocol.requests(host: "mint-anonymous.test").isEmpty)
    }
}

extension UsesEnvironment {
    @Suite struct ModeEnvironmentTests {
        @Test func neverReadsTheEnvironmentInClientMode() async throws {
            try await withEnvironmentKey("dtx_from_env") {
                let client = DetoxifyClient(
                    mode: .client, baseURL: URL(string: "https://client-env.test")!,
                    session: StubProtocol.session(host: "client-env.test") { _ in
                        (200, [:], scoresBody())
                    })
                _ = try await client.analyze("hi")
            }
            #expect(authorizations(host: "client-env.test") == [nil])
        }

        /// A client as one made on a device is, where client mode is the platform's default.
        func onADevice(
            mode: Mode? = nil, apiKey: DetoxifyClient.APIKeySource = .environment, host: String
        ) -> DetoxifyClient {
            DetoxifyClient(
                mode: mode, platformDefault: .client, apiKey: apiKey,
                baseURL: URL(string: "https://\(host)")!, timeout: .seconds(5), maxRetries: 0,
                cache: nil,
                session: StubProtocol.session(host: host) { _ in (200, [:], scoresBody()) },
                sleep: { _ in }, now: monotonicNow)
        }

        @Test func neverReadsTheEnvironmentWhereClientModeIsTheDefault() async throws {
            try await withEnvironmentKey("dtx_from_env") {
                let client = onADevice(host: "device-env.test")
                #expect(client.mode == .client)
                _ = try await client.analyze("hi")
                let error = await #expect(throws: DetoxifyError.self) {
                    try await client.createPublishableKey()
                }
                #expect(error?.code == "invalid_configuration")
            }
            #expect(authorizations(host: "device-env.test") == [nil])
        }

        @Test func refusesAnAPIKeyWhereClientModeIsTheDefault() async throws {
            let client = onADevice(apiKey: .given("dtx_secret_value"), host: "device-key.test")
            #expect(client.mode == .client)
            let error = try #require(await failure(of: client) as? DetoxifyError)
            #expect(error.code == "invalid_configuration")
            #expect(!"\(error)".contains("secret_value"))
            #expect(StubProtocol.requests(host: "device-key.test").isEmpty)
        }

        @Test func isInServerModeOnADeviceOnlyWhenItIsNamed() async throws {
            try await withEnvironmentKey("dtx_from_env") {
                let fromEnvironment = onADevice(mode: .server, host: "device-server.test")
                let given = onADevice(
                    mode: .server, apiKey: .given("dtx_given"), host: "device-server.test")
                #expect(fromEnvironment.mode == .server)
                _ = try await fromEnvironment.analyze("hi")
                _ = try await given.analyze("hi")
            }
            #expect(
                authorizations(host: "device-server.test")
                    == ["Bearer dtx_from_env", "Bearer dtx_given"])
        }

        @Test func readsTheEnvironmentWhenServerModeIsNamed() async throws {
            try await withEnvironmentKey("dtx_from_env") {
                let client = DetoxifyClient(
                    mode: .server, baseURL: URL(string: "https://server-env.test")!,
                    session: StubProtocol.session(host: "server-env.test") { _ in
                        (200, [:], scoresBody())
                    })
                #expect(client.mode == .server)
                _ = try await client.analyze("hi")
            }
            #expect(authorizations(host: "server-env.test") == ["Bearer dtx_from_env"])
        }

        @Test func refusesAPublishableKeyFoundInTheEnvironment() async throws {
            let error = await withEnvironmentKey("dtxp_misplaced") {
                await failure(
                    of: DetoxifyClient(
                        baseURL: URL(string: "https://env-pk.test")!,
                        session: StubProtocol.session(host: "env-pk.test") { _ in
                            (200, [:], scoresBody())
                        }))
            }
            #expect((error as? DetoxifyError)?.code == "invalid_configuration")
            #expect(StubProtocol.requests(host: "env-pk.test").isEmpty)
        }
    }
}

/// A device key whose private key is not CryptoKit's to hold: a fixed public point and a
/// signature that is only the right size. Enough where nothing verifies the proof.
private func testDeviceKey() throws -> DeviceKey {
    try DeviceKey(publicKey: Data(1...64)) { _ in Data(repeating: 7, count: 64) }
}

private func decoded(_ base64URL: Substring) throws -> Data {
    var text = base64URL.replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    while text.count % 4 != 0 { text += "=" }
    return try #require(Data(base64Encoded: text))
}

@Suite struct DeviceKeyTests {
    @Test func hashesAsTheStandardsExamplesDo() {
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        #expect(
            hex(portableSHA256(Data()))
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(
            hex(portableSHA256(Data("abc".utf8)))
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(
            hex(
                portableSHA256(
                    Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)))
                == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        // Every length around the padding's edges, against the platform's own.
        for length in [55, 56, 57, 63, 64, 65, 119, 120, 1000] {
            let data = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            #expect(portableSHA256(data) == sha256(data))
        }
    }

    @Test func namesAPublicKeyByItsRFC7638Thumbprint() throws {
        // The key of RFC 7515's appendix A.3, and its thumbprint worked out separately.
        let x = try decoded("f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU")
        let y = try decoded("x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0")
        let raw = try DeviceKey(publicKey: x + y) { _ in Data() }
        let x963 = try DeviceKey(publicKey: [4] + x + y) { _ in Data() }
        #expect(raw.thumbprint == "oKIywvGUpTVTyxMQ3bwIIeQUudfr_CkLMjCE19ECD-U")
        #expect(x963.thumbprint == raw.thumbprint)
    }

    @Test func refusesAPublicKeyThatIsNotAP256Point() {
        for bytes in [Data(), Data(count: 32), Data(count: 65), Data(count: 97)] {
            let error = #expect(throws: DetoxifyError.self) {
                try DeviceKey(publicKey: bytes) { _ in Data() }
            }
            #expect(error?.code == "invalid_configuration")
        }
    }

    @Test func readsASignatureGivenAsDER() throws {
        // r has its high bit set, so DER puts a zero before it; s is short, so it has lost one.
        let r = [UInt8](repeating: 0xAB, count: 32)
        let s = [UInt8](repeating: 0x11, count: 31)
        let der = Data([0x30, 0x44, 0x02, 0x21, 0x00] + r + [0x02, 0x1F] + s)
        #expect(try DeviceKey.rawSignature(der) == Data(r + [0] + s))
        #expect(try DeviceKey.rawSignature(Data(count: 64)) == Data(count: 64))
        for bad in [Data(), Data(count: 63), Data([0x30, 0x02, 0x02, 0x00]), der.dropLast()] {
            #expect(throws: DetoxifyError.self) { try DeviceKey.rawSignature(bad) }
        }
    }

    @Test func signsNothingWithoutAPublishableKey() async throws {
        let client = appClient(host: "device-anonymous.test", deviceKey: try testDeviceKey())
        _ = try await client.analyze("hi")
        let request = try #require(StubProtocol.requests(host: "device-anonymous.test").first)
        #expect(request.headers["DPoP"] == nil)
        #expect(request.headers["Authorization"] == nil)
    }

    @Test func passesOnWhatSigningThrows() async throws {
        let device = try DeviceKey(publicKey: Data(1...64)) { _ in throw ServerSaidNo() }
        let client = appClient(
            host: "device-throws.test", publishableKey: "dtxp_app", deviceKey: device)
        #expect(await failure(of: client) is ServerSaidNo)
        #expect(StubProtocol.requests(host: "device-throws.test").isEmpty)
    }

    #if canImport(CryptoKit)
        @Test func keepsItsThumbprintForTheSamePrivateKey() {
            let privateKey = P256.Signing.PrivateKey()
            let device = DeviceKey(privateKey)
            #expect(device.thumbprint.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil)
            #expect(DeviceKey(privateKey).thumbprint == device.thumbprint)
            #expect(DeviceKey().thumbprint != device.thumbprint)
        }

        /// The thumbprint of the key a proof says it was signed with (its header's `jwk`).
        func thumbprint(namedBy proof: String) throws -> String {
            struct Header: Decodable {
                struct JWK: Decodable {
                    var x: String
                    var y: String
                }
                var jwk: JWK
            }
            let header = try JSONDecoder().decode(
                Header.self, from: decoded(try #require(proof.split(separator: ".").first)))
            return try DeviceKey(publicKey: decoded(header.jwk.x[...]) + decoded(header.jwk.y[...]))
            {
                _ in Data()
            }.thumbprint
        }

        @Test func makesADeviceKeyForAKeyFunctionThatTakesOne() async throws {
            let given = Locked<[String]>([])
            let client = DetoxifyClient(
                publishableKey: { device in
                    let fetch = given.withValue { thumbprints in
                        thumbprints.append(device.thumbprint)
                        return thumbprints.count
                    }
                    return "dtxp_\(fetch)"
                },
                baseURL: URL(string: "https://device-made.test")!, cache: nil,
                session: StubProtocol.session(host: "device-made.test") { request in
                    request.headers["Authorization"] == "Bearer dtxp_1"
                        ? (401, [:], errorBody("publishable_key_expired"))
                        : (200, [:], scoresBody())
                })
            #expect(client.mode == .client)
            _ = try await client.analyze("hi")
            _ = try await client.analyze("again")

            // One key for the client's life: the same at the first fetch and at the refetch.
            let thumbprints = given.current
            #expect(thumbprints.count == 2)
            #expect(thumbprints[0].wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil)
            #expect(thumbprints[1] == thumbprints[0])

            let requests = StubProtocol.requests(host: "device-made.test")
            #expect(
                requests.map { $0.headers["Authorization"] }
                    == ["Bearer dtxp_1", "Bearer dtxp_2", "Bearer dtxp_2"])
            for request in requests {
                let proof = try #require(request.headers["DPoP"])
                #expect(try thumbprint(namedBy: proof) == thumbprints[0])
            }

            // And a key of its own for each client.
            let other = DetoxifyClient(
                publishableKey: { device in
                    given.withValue { $0.append(device.thumbprint) }
                    return "dtxp_other"
                },
                baseURL: URL(string: "https://device-made.test")!, cache: nil,
                session: StubProtocol.session(host: "device-made.test") { _ in
                    (200, [:], scoresBody())
                })
            _ = try await other.analyze("hi")
            #expect(given.current.last != thumbprints[0])
        }

        @Test func givesAKeyFunctionTheDeviceKeyItWasGiven() async throws {
            let privateKey = P256.Signing.PrivateKey()
            let device = DeviceKey(privateKey)
            let given = Locked<[String]>([])
            let client = DetoxifyClient(
                publishableKey: { device in
                    given.withValue { $0.append(device.thumbprint) }
                    return "dtxp_app"
                },
                deviceKey: device,
                baseURL: URL(string: "https://device-given.test")!, cache: nil,
                session: StubProtocol.session(host: "device-given.test") { _ in
                    (200, [:], scoresBody())
                })
            _ = try await client.analyze("hi")

            #expect(given.current == [device.thumbprint])
            let request = try #require(StubProtocol.requests(host: "device-given.test").first)
            let proof = try #require(request.headers["DPoP"])
            #expect(try thumbprint(namedBy: proof) == device.thumbprint)
            let parts = proof.split(separator: ".")
            #expect(
                privateKey.publicKey.isValidSignature(
                    try P256.Signing.ECDSASignature(rawRepresentation: decoded(parts[2])),
                    for: Data("\(parts[0]).\(parts[1])".utf8)))
        }

        @Test func signsNothingForAKeyFunctionThatTakesNoDeviceKey() async throws {
            let client = DetoxifyClient(
                publishableKey: { "dtxp_app" },
                baseURL: URL(string: "https://device-none.test")!, cache: nil,
                session: StubProtocol.session(host: "device-none.test") { _ in
                    (200, [:], scoresBody())
                })
            _ = try await client.analyze("hi")
            let request = try #require(StubProtocol.requests(host: "device-none.test").first)
            #expect(request.headers["Authorization"] == "Bearer dtxp_app")
            #expect(request.headers["DPoP"] == nil)
        }

        @Test func signsEveryRequestWithAProofOfItsOwn() async throws {
            struct Header: Decodable {
                struct JWK: Decodable, Equatable {
                    var kty: String
                    var crv: String
                    var x: String
                    var y: String
                }
                var typ: String
                var alg: String
                var jwk: JWK
            }
            struct Payload: Decodable {
                var jti: String
                var htm: String
                var htu: String
                var iat: Int
                var ath: String
            }

            let privateKey = P256.Signing.PrivateKey()
            let answers = Locked(0)
            let client = DetoxifyClient(
                mode: .client, publishableKey: "dtxp_app", deviceKey: DeviceKey(privateKey),
                baseURL: URL(string: "https://device-proof.test/base")!,
                timeout: .seconds(5), maxRetries: 1, cache: nil,
                session: StubProtocol.session(host: "device-proof.test") { _ in
                    let first = answers.withValue { count in
                        count += 1
                        return count == 1
                    }
                    return first ? (503, [:], errorBody("overloaded")) : (200, [:], scoresBody())
                },
                sleep: { _ in }, now: monotonicNow)
            _ = try await client.analyze("hi")

            let proofs = StubProtocol.requests(host: "device-proof.test").compactMap {
                $0.headers["DPoP"]
            }
            #expect(proofs.count == 2)
            var seen: Set<String> = []
            for proof in proofs {
                let parts = proof.split(separator: ".")
                try #require(parts.count == 3)
                let header = try JSONDecoder().decode(Header.self, from: decoded(parts[0]))
                let payload = try JSONDecoder().decode(Payload.self, from: decoded(parts[1]))
                let point = privateKey.publicKey.rawRepresentation
                #expect(header.typ == "dpop+jwt")
                #expect(header.alg == "ES256")
                #expect(
                    header.jwk
                        == .init(
                            kty: "EC", crv: "P-256", x: point.prefix(32).base64URLEncoded,
                            y: point.suffix(32).base64URLEncoded))
                #expect(payload.htm == "POST")
                #expect(payload.htu == "https://device-proof.test/base/v1/analyze")
                #expect(abs(payload.iat - Int(Date().timeIntervalSince1970)) < 60)
                #expect(payload.ath == sha256(Data("dtxp_app".utf8)).base64URLEncoded)
                seen.insert(payload.jti)

                let signature = try P256.Signing.ECDSASignature(
                    rawRepresentation: decoded(parts[2]))
                #expect(
                    privateKey.publicKey.isValidSignature(
                        signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
            }
            #expect(seen.count == 2)
        }
    #endif
}

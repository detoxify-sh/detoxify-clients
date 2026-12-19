import Foundation
import Testing

@testable import DetoxifySh

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// Every test that reads or sets DETOXIFY_API_KEY is nested here, so they run one at a time
/// while the rest run in parallel.
@Suite(.serialized) enum UsesEnvironment {}

/// Sets DETOXIFY_API_KEY (or unsets it, for nil) for the length of `body`, then restores it.
func withEnvironmentKey<T>(_ value: String?, _ body: () async throws -> T) async rethrows -> T {
    let saved = ProcessInfo.processInfo.environment["DETOXIFY_API_KEY"]
    func set(_ value: String?) {
        if let value { setenv("DETOXIFY_API_KEY", value, 1) } else { unsetenv("DETOXIFY_API_KEY") }
    }
    set(value)
    defer { set(saved) }
    return try await body()
}

/// Any JSON value, for comparing what the cases expect with what arrived.
enum JSON: Decodable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSON].self))
        }
    }

    static func from<T: Encodable>(_ value: T) throws -> JSON {
        try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(value))
    }
}

/// A value several tasks write to.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value { withValue { $0 } }
}

/// A port nothing listens on: bound to find a free one, then closed.
func closedPort() throws -> Int {
    #if canImport(Darwin)
        let stream = SOCK_STREAM
    #else
        let stream = Int32(SOCK_STREAM.rawValue)
    #endif
    let socketFD = socket(AF_INET, stream, 0)
    guard socketFD >= 0 else { throw POSIXError(.EIO) }
    defer { close(socketFD) }

    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
            bind(socketFD, generic, length) == 0 && getsockname(socketFD, generic, &length) == 0
        }
    }
    guard bound else { throw POSIXError(.EIO) }
    return Int(UInt16(bigEndian: address.sin_port))
}

/// Answers requests in place of the network, by host: each test uses a host of its own, so
/// tests running at once do not see each other's requests.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Seen: Sendable {
        var url: URL
        var headers: [String: String]
        var body: Data
        var timeoutInterval: TimeInterval = 0
        var method: String = ""
    }

    typealias Handler =
        @Sendable (Seen) throws -> (status: Int, headers: [String: String], body: Data)

    private static let handlers = Locked<[String: Handler]>([:])
    private static let seen = Locked<[String: [Seen]]>([:])

    /// A session whose requests to `https://<host>/…` are answered by `handler`.
    static func session(host: String, _ handler: @escaping Handler) -> URLSession {
        handlers.withValue { $0[host] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func requests(host: String) -> [Seen] { seen.current[host] ?? [] }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let request = Seen(
            url: url, headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request),
            timeoutInterval: request.timeoutInterval, method: request.httpMethod ?? "")
        let host = url.host ?? ""
        Self.seen.withValue { $0[host, default: []].append(request) }
        do {
            guard let handler = Self.handlers.current[host] else { throw URLError(.cannotFindHost) }
            let (status, headers, body) = try handler(request)
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    /// What was sent: URLSession hands a protocol the body as a stream, not as `httpBody`.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { return body }
            body.append(buffer, count: read)
        }
    }
}

/// A successful answer's body.
func scoresBody(toxicity: Double = 0.1) -> Data {
    Data(
        """
        {"model":"detoxify","scores":{"toxicity":\(toxicity),"severe_toxicity":0.1,"obscene":0.1,\
        "threat":0.1,"insult":0.1,"identity_attack":0.1}}
        """.utf8
    )
}

func errorBody(_ code: String, _ message: String = "Message.") -> Data {
    Data(#"{"error":{"code":"\#(code)","message":"\#(message)"}}"#.utf8)
}

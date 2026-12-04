import Foundation

#if canImport(FoundationNetworking)
    // On Linux, URLSession lives in its own module.
    import FoundationNetworking
#endif

/// The Detoxify API.
///
/// ```swift
/// let detoxify = DetoxifyClient() // reads DETOXIFY_API_KEY
/// let result = try await detoxify.analyze("You are a wonderful person")
/// ```
///
/// Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
/// network failures) are retried, waiting as the API asks or backing off. A call the API
/// served but whose answer was lost on the way back is charged again when retried.
///
/// Results are cached in memory (see `CacheOptions`); errors never are. Keep one client for
/// the life of the app and share it: it is `Sendable`.
public final class DetoxifyClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.detoxify.sh")!

    /// `DETOXIFY_API_KEY` from the environment, or nil if it is unset or empty. The default for
    /// `apiKey`, read each time a client is made.
    public static var environmentAPIKey: String? {
        ProcessInfo.processInfo.environment["DETOXIFY_API_KEY"]
    }

    public let baseURL: URL
    /// How long one attempt may take.
    public let timeout: Duration
    /// How many times a call that may succeed if repeated is retried.
    public let maxRetries: Int
    /// Whether a text longer than `maxTextLength` is sent as several requests.
    public let splitLongTexts: Bool

    private let apiKey: String?
    private let endpoint: URL
    private let session: URLSession
    private let cache: ResultCache?
    private let sleep: @Sendable (Duration) async throws -> Void

    /// - Parameters:
    ///   - apiKey: Your API key (`dtx_…`). Defaults to `DETOXIFY_API_KEY`. Pass `nil` to call
    ///     without a key, whatever the environment holds; calls without a key get the small
    ///     anonymous allowance.
    ///   - baseURL: Defaults to `https://api.detoxify.sh`.
    ///   - timeout: How long one attempt may take. Default 30 seconds.
    ///   - maxRetries: How many times to retry a call that may succeed if retried. Default 2.
    ///   - cache: Keeps recent results in memory. Default 1,000 results for six hours; `nil`
    ///     turns it off.
    ///   - splitLongTexts: Sends a text longer than the API takes in one request
    ///     (`maxTextLength`) as several, cut between sentences where it can be. Default true.
    ///     Each segment is a request of its own, and is charged as one. With `false` a long
    ///     text is sent whole and the API refuses it (`.invalidRequest`).
    ///   - session: The `URLSession` to send requests with. Default `URLSession.shared`.
    //
    // The key's default is an expression rather than nil-means-environment, because Swift
    // evaluates a default argument at each call: omitting the key reads the environment, and
    // an explicit nil can then mean "no key", with no double optional.
    public convenience init(
        apiKey: String? = DetoxifyClient.environmentAPIKey,
        baseURL: URL = DetoxifyClient.defaultBaseURL,
        timeout: Duration = .seconds(30),
        maxRetries: Int = 2,
        cache: CacheOptions? = .default,
        splitLongTexts: Bool = true,
        session: URLSession = .shared
    ) {
        self.init(
            apiKey: apiKey,
            baseURL: baseURL,
            timeout: timeout,
            maxRetries: maxRetries,
            cache: cache,
            splitLongTexts: splitLongTexts,
            session: session,
            sleep: { try await Task.sleep(for: $0) },
            now: monotonicNow
        )
    }

    /// With the waits between retries and the cache's clock replaced: for tests.
    init(
        apiKey: String? = DetoxifyClient.environmentAPIKey,
        baseURL: URL,
        timeout: Duration,
        maxRetries: Int,
        cache: CacheOptions?,
        splitLongTexts: Bool = true,
        session: URLSession,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        now: @escaping @Sendable () -> Duration
    ) {
        precondition(timeout > .zero, "timeout must be more than zero.")
        precondition(maxRetries >= 0, "maxRetries must be 0 or more.")
        // An empty key, as an unset-but-exported variable gives, means no key rather than a
        // key the API will refuse.
        self.apiKey = apiKey.flatMap { $0.isEmpty ? nil : $0 }
        self.baseURL = baseURL
        self.timeout = timeout
        self.maxRetries = maxRetries
        self.splitLongTexts = splitLongTexts
        self.session = session
        self.sleep = sleep
        self.cache = cache.flatMap { $0.maxSize == 0 ? nil : ResultCache($0, now: now) }

        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        endpoint = URL(string: base + "/v1/analyze")!
    }

    /// Scores one piece of text.
    ///
    /// A text too long for one request is sent in segments (see `splitLongTexts`), and each
    /// score is the highest among them: a text is as toxic as its worst part. Use
    /// `analyzeSegments(_:)` for each segment's own scores.
    ///
    /// - Throws: `DetoxifyError`, or `CancellationError` if the calling task is cancelled
    ///   (which also cancels any wait before a retry).
    public func analyze(_ text: String) async throws -> AnalyzeResult {
        let results = try await analyzeSegments(text)
        var result = results[0]
        for other in results.dropFirst() { result.scores.raise(to: other.scores) }
        return result
    }

    /// Scores a text segment by segment: one result for each segment it was sent in, in
    /// order. Always an array, of one result when the text fits in one request (or
    /// `splitLongTexts` is off). Segments are sent one after another; the first error is
    /// thrown and nothing more is sent.
    ///
    /// - Throws: As `analyze(_:)` does.
    public func analyzeSegments(_ text: String) async throws -> [AnalyzeResult] {
        var results: [AnalyzeResult] = []
        for segment in splitLongTexts ? segments(of: text) : [text] {
            results.append(try await analyzeOne(segment))
        }
        return results
    }

    /// One request's worth of text: from the cache, or from the API with retries.
    private func analyzeOne(_ text: String) async throws -> AnalyzeResult {
        if let cached = await cache?.result(for: text) { return cached }
        let body = try JSONEncoder().encode(["text": text])

        var retry = 0
        while true {
            switch try await attempt(body) {
            case .success(let result):
                await cache?.store(result, for: text)
                return result
            case .failure(let error, let retryable):
                guard retryable, retry < maxRetries else { throw error }
                let wait =
                    error.retryAfter.map { min($0, Self.maxRetryAfter) }
                    ?? .seconds(0.5 * pow(2, Double(retry)) * Double.random(in: 0.5..<1.5))
                try Task.checkCancellation()
                try await sleep(wait)
                try Task.checkCancellation()
                retry += 1
            }
        }
    }

    // MARK: - One attempt

    /// The longest wait a `Retry-After` can ask for; a longer one is waited this long.
    static let maxRetryAfter = Duration.seconds(60)

    /// Codes that may succeed if the same call is made again.
    static let retriedCodes: Set<String> = [
        "rate_limited", "overloaded", "auth_unavailable", "metering_unavailable",
        "analysis_failed", "analysis_timeout",
    ]

    static let userAgent: String = {
        #if os(macOS)
            let os = "macOS"
        #elseif os(iOS)
            let os = "iOS"
        #elseif os(tvOS)
            let os = "tvOS"
        #elseif os(watchOS)
            let os = "watchOS"
        #elseif os(visionOS)
            let os = "visionOS"
        #elseif os(Linux)
            let os = "Linux"
        #elseif os(Windows)
            let os = "Windows"
        #else
            let os = "unknown"
        #endif
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "detoxify-sh-swift/\(detoxifyVersion) (swift; \(os) "
            + "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion))"
    }()

    private enum Outcome {
        case success(AnalyzeResult)
        case failure(DetoxifyError, retryable: Bool)
    }

    /// What arrived, copied out of the `URLResponse` so it can cross tasks.
    private struct Response: Sendable {
        var status: Int
        var retryAfter: String?
        var body: Data
    }

    private struct TimedOut: Error, CustomStringConvertible {
        var description: String { "The attempt timed out." }
    }

    private func attempt(_ body: Data) async throws -> Outcome {
        try Task.checkCancellation()
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        // A backstop only: URLSession's own timeout is reset by every byte that arrives, so
        // the race below is what bounds the whole attempt.
        request.timeoutInterval = timeout.timeInterval
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let apiKey { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }

        let response: Response
        do {
            response = try await send(request)
        } catch {
            // The caller's own cancellation is theirs to see, not a network failure to retry.
            if Task.isCancelled { throw CancellationError() }
            let timedOut = error is TimedOut
            return .failure(
                DetoxifyError(
                    kind: .network,
                    code: nil,
                    status: nil,
                    message: timedOut
                        ? "The API did not answer within \(timeout)."
                        : "The API could not be reached.",
                    underlyingError: error
                ),
                retryable: true
            )
        }

        let retryAfter = Self.parseRetryAfter(response.retryAfter)
        if response.status == 200 {
            if let result = try? JSONDecoder().decode(AnalyzeResult.self, from: response.body) {
                return .success(result)
            }
            return .failure(Self.unexpected(response.status, retryAfter), retryable: false)
        }
        guard
            let error = Self.readError(
                response.body, status: response.status, retryAfter: retryAfter)
        else {
            return .failure(
                Self.unexpected(response.status, retryAfter),
                retryable: (502...504).contains(response.status)
            )
        }
        return .failure(error, retryable: Self.retriedCodes.contains(error.code ?? ""))
    }

    /// Sends the request, giving up after `timeout`.
    private func send(_ request: URLRequest) async throws -> Response {
        let session = session
        let timeout = timeout
        return try await withThrowingTaskGroup(of: Response.self) { group in
            group.addTask {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                return Response(
                    status: http.statusCode,
                    retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                    body: data
                )
            }
            group.addTask {
                // Real time, not the injected sleep: that one stands for the waits between
                // attempts, which tests skip.
                try await Task.sleep(for: timeout)
                throw TimedOut()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private static func unexpected(_ status: Int, _ retryAfter: Duration?) -> DetoxifyError {
        DetoxifyError(
            kind: .other,
            code: "unexpected_response",
            status: status,
            message: "The API answered with an unexpected response (HTTP \(status)).",
            retryAfter: retryAfter
        )
    }

    /// The API's error, or nil if the body is not one.
    private static func readError(_ body: Data, status: Int, retryAfter: Duration?)
        -> DetoxifyError?
    {
        guard
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let error = json["error"] as? [String: Any],
            let code = error["code"] as? String,
            let message = error["message"] as? String
        else { return nil }

        let details = (error["details"] as? [Any]).map { list in
            list.compactMap { $0 as? [String: Any] }.map { detail in
                DetoxifyError.Detail(
                    path: detail["path"].map { "\($0)" } ?? "",
                    message: detail["message"].map { "\($0)" } ?? ""
                )
            }
        }
        return DetoxifyError(
            kind: DetoxifyError.kind(for: code),
            code: code,
            status: status,
            message: message,
            details: details,
            helpURL: (error["help_url"] as? String).flatMap { URL(string: $0) },
            retryAfter: retryAfter
        )
    }

    /// `Retry-After`, from either form it may take: seconds, or an HTTP date.
    static func parseRetryAfter(_ value: String?, now: Date = Date()) -> Duration? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
            return nil
        }
        if value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber), let seconds = Int(value) {
            return .seconds(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return .seconds(max(0, Int(date.timeIntervalSince(now).rounded(.up))))
    }
}

extension Duration {
    /// In seconds, as `TimeInterval` and `URLRequest` want it.
    var timeInterval: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}

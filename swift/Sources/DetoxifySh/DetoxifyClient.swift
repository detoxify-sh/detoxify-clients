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
/// Results are cached in memory (see `CacheOptions`), or in a store you give as `cache` (see
/// `CacheStore`); errors never are. Keep one client for the life of the app and share it: it
/// is `Sendable`.
///
/// In an app on someone's device, never use your API key. Your server mints a short-lived
/// publishable key (`createPublishableKey`), and the app uses that:
///
/// ```swift
/// let detoxify = DetoxifyClient(
///     publishableKey: { device in try await myServer.detoxifyKey(device: device.thumbprint) })
/// ```
///
/// Giving a publishable key puts the client in client mode. With none given, the mode is
/// `Mode.platformDefault`: client mode on iOS, tvOS, watchOS and visionOS, where the code can
/// only be on someone's device, and server mode on macOS and Linux. A `mode:` you name always
/// wins.
///
/// A client set up in a way it refuses (an API key in client mode, a publishable key in server
/// mode) is still made, so that making one never throws; every call on it then throws a
/// `DetoxifyError` with code `invalid_configuration`, before anything is sent.
public final class DetoxifyClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.detoxify.sh")!

    /// `DETOXIFY_API_KEY` from the environment, or nil if it is unset. What a client in server
    /// mode uses when it is given no `apiKey`, read each time one is made.
    public static var environmentAPIKey: String? {
        ProcessInfo.processInfo.environment["DETOXIFY_API_KEY"]
    }

    /// Where the client runs: `.server` with an API key, `.client` with a publishable key.
    public let mode: Mode
    /// The model calls are scored with unless they name one; nil for the API's default.
    public let model: String?
    public let baseURL: URL
    /// How long one attempt may take.
    public let timeout: Duration
    /// How many times a call that may succeed if repeated is retried.
    public let maxRetries: Int
    /// Whether a text longer than its model takes (`maxTextLengths`) is sent as several
    /// requests.
    public let splitLongTexts: Bool
    /// How long one read or write of a cache store may take. Only a client given a store
    /// uses it.
    public let cacheTimeout: Duration

    private let apiKey: String?
    /// Client mode: the publishable key in use, and how to get another.
    private let publishableKeys: PublishableKeys?
    private let deviceKey: DeviceKey?
    /// What is wrong with how the client was set up, thrown by every call.
    private let misconfiguration: DetoxifyError?
    private let endpoint: URL
    private let publishableKeysEndpoint: URL
    /// Where results are fetched: what a result's id is added to.
    private let resultsBase: String
    private let session: URLSession
    private let cache: ResultCache?
    /// Where results are kept in place of `cache`, and who hears of its failures.
    private let store: (any CacheStore)?
    private let onCacheError: CacheErrorHandler?
    private let sleep: @Sendable (Duration) async throws -> Void

    /// A client given no key: on your server it reads `DETOXIFY_API_KEY`, and in an app it
    /// calls without one.
    ///
    /// - Parameters:
    ///   - mode: Defaults to `Mode.platformDefault`: `.client` on iOS, tvOS, watchOS and
    ///     visionOS, `.server` on macOS and Linux. In server mode `DETOXIFY_API_KEY` is the
    ///     key (calls without one get the small anonymous allowance). In client mode the
    ///     environment is never read and calls are anonymous.
    ///   - model: The model to score with, for every call that does not name one itself:
    ///     `"textdetox"`, say, which reads many languages, returns only `toxicity`, needs a
    ///     paid plan and costs more units. Default: none, which is the API's default model
    ///     (`original`).
    ///   - baseURL: Defaults to `https://api.detoxify.sh`.
    ///   - timeout: How long one attempt may take. Default 30 seconds.
    ///   - maxRetries: How many times to retry a call that may succeed if retried. Default 2.
    ///   - cache: Keeps recent results in memory. Default 1,000 results for six hours; `nil`
    ///     turns it off. A `CacheStore` here keeps them there instead (the initializers in
    ///     `CacheStore.swift`).
    ///   - splitLongTexts: Sends a text longer than the model takes in one request
    ///     (`maxTextLengths`) as several, cut between sentences where it can be. Default true.
    ///     Each segment is a request of its own, and is charged as one. With `false` a long
    ///     text is sent whole and the API refuses it (`.invalidRequest`).
    ///   - session: The `URLSession` to send requests with. Default `URLSession.shared`.
    //
    // This and the next are two initializers, not one with a default for `apiKey`, so that
    // leaving the key out (read the environment, in server mode only) and passing nil (no
    // key) stay different things with no double optional.
    public convenience init(
        mode: Mode = .platformDefault,
        model: String? = nil,
        baseURL: URL = DetoxifyClient.defaultBaseURL,
        timeout: Duration = .seconds(30),
        maxRetries: Int = 2,
        cache: CacheOptions? = .default,
        splitLongTexts: Bool = true,
        session: URLSession = .shared
    ) {
        self.init(
            mode: mode,
            apiKey: .environment,
            model: model,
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

    /// A client for your server, with the API key you give it.
    ///
    /// - Parameters:
    ///   - mode: Defaults to `Mode.platformDefault`, as in the initializer without a key. So
    ///     on iOS, tvOS, watchOS and visionOS an API key is refused unless you name
    ///     `mode: .server`: there the code can only be in an app, where the key could be read.
    ///   - apiKey: Your API key (`dtx_…`). `nil` calls without a key, whatever the
    ///     environment holds.
    ///
    /// The other parameters are as in the initializer without a key.
    public convenience init(
        mode: Mode = .platformDefault,
        apiKey: String?,
        model: String? = nil,
        baseURL: URL = DetoxifyClient.defaultBaseURL,
        timeout: Duration = .seconds(30),
        maxRetries: Int = 2,
        cache: CacheOptions? = .default,
        splitLongTexts: Bool = true,
        session: URLSession = .shared
    ) {
        self.init(
            mode: mode,
            apiKey: .given(apiKey),
            model: model,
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

    /// A client for an app, with a publishable key your server minted.
    ///
    /// `DETOXIFY_API_KEY` is never read and an API key is refused. A key given as a string
    /// cannot be replaced when it expires; give a function instead (the next initializers)
    /// and the client fetches a new one by itself.
    ///
    /// - Parameters:
    ///   - mode: `.client`, on every platform: a publishable key has no other use. It is here
    ///     for code that takes its mode from elsewhere; `.server` makes a client that refuses
    ///     every call.
    ///   - publishableKey: A publishable key (`dtxp_…`) from your server.
    ///   - deviceKey: The device key the publishable key is locked to; each request is then
    ///     signed with it.
    ///
    /// The other parameters are as in the initializer without a key.
    public convenience init(
        mode: Mode = .client,
        publishableKey: String,
        deviceKey: DeviceKey? = nil,
        model: String? = nil,
        baseURL: URL = DetoxifyClient.defaultBaseURL,
        timeout: Duration = .seconds(30),
        maxRetries: Int = 2,
        cache: CacheOptions? = .default,
        splitLongTexts: Bool = true,
        session: URLSession = .shared
    ) {
        self.init(
            mode: mode,
            apiKey: .environment,
            publishableKey: publishableKey,
            deviceKey: deviceKey,
            model: model,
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

    /// A client for an app, which fetches its publishable keys itself.
    ///
    /// `publishableKey` is called before the first request that needs a key, and again when
    /// the API says the key has expired; the request is then sent again with the new key.
    /// Calls made together share one fetch. What it throws is thrown by `analyze`, unchanged.
    ///
    /// ```swift
    /// let detoxify = DetoxifyClient(publishableKey: { try await myServer.detoxifyKey() })
    /// ```
    ///
    /// - Parameters:
    ///   - mode: `.client`, on every platform (see the initializer that takes a string).
    ///   - publishableKey: Fetches a publishable key (`dtxp_…`), usually from a route on your
    ///     own server that calls `createPublishableKey`.
    ///   - deviceKey: The device key the publishable keys are locked to; each request is then
    ///     signed with it. Left out, no request is signed. To lock the keys to the device
    ///     without making a device key yourself, give a function that takes one (the next
    ///     initializer).
    ///
    /// The other parameters are as in the initializer without a key.
    public convenience init(
        mode: Mode = .client,
        publishableKey: @escaping PublishableKeyProvider,
        deviceKey: DeviceKey? = nil,
        model: String? = nil,
        baseURL: URL = DetoxifyClient.defaultBaseURL,
        timeout: Duration = .seconds(30),
        maxRetries: Int = 2,
        cache: CacheOptions? = .default,
        splitLongTexts: Bool = true,
        session: URLSession = .shared
    ) {
        self.init(
            mode: mode,
            apiKey: .environment,
            publishableKeyProvider: publishableKey,
            deviceKey: deviceKey,
            model: model,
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

    #if canImport(CryptoKit)
        /// A client for an app, which fetches publishable keys locked to this device.
        ///
        /// `publishableKey` is given the device's key each time it is called (always the
        /// same one). It sends the key's `thumbprint` to your server, which mints a
        /// publishable key locked to it (`createPublishableKey(deviceKey:)`), and the client
        /// signs every request with the device key. Otherwise it is called as the function
        /// without a parameter is.
        ///
        /// ```swift
        /// let detoxify = DetoxifyClient(
        ///     publishableKey: { device in
        ///         try await myServer.detoxifyKey(device: device.thumbprint)
        ///     })
        /// ```
        ///
        /// Not on Linux, which has no CryptoKit to make a device key with: there, make a
        /// `DeviceKey(publicKey:sign:)` and give it as `deviceKey` beside a function that
        /// takes no parameter.
        ///
        /// - Parameters:
        ///   - mode: `.client`, on every platform (see the initializer that takes a string).
        ///   - publishableKey: Fetches a publishable key (`dtxp_…`) locked to the device key
        ///     it is given.
        ///   - deviceKey: The device key to use, such as one in the Secure Enclave. Left out,
        ///     the client makes one (`DeviceKey()`), held in memory for as long as the client
        ///     is.
        ///
        /// The other parameters are as in the initializer without a key.
        public convenience init(
            mode: Mode = .client,
            publishableKey: @escaping DevicePublishableKeyProvider,
            deviceKey: DeviceKey? = nil,
            model: String? = nil,
            baseURL: URL = DetoxifyClient.defaultBaseURL,
            timeout: Duration = .seconds(30),
            maxRetries: Int = 2,
            cache: CacheOptions? = .default,
            splitLongTexts: Bool = true,
            session: URLSession = .shared
        ) {
            let device = deviceKey ?? DeviceKey()
            self.init(
                mode: mode,
                apiKey: .environment,
                publishableKeyProvider: { try await publishableKey(device) },
                deviceKey: device,
                model: model,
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
    #endif

    /// Where the API key comes from.
    enum APIKeySource {
        /// None was given: `DETOXIFY_API_KEY` in server mode, and no key in client mode.
        case environment
        /// This one, or no key for nil, whatever the environment holds.
        case given(String?)
    }

    /// The mode a client is in: the one named; else client mode if it was given a publishable
    /// key, which has no other use; else the platform's default.
    static func mode(named mode: Mode?, hasPublishableKey: Bool, platformDefault: Mode) -> Mode {
        mode ?? (hasPublishableKey ? .client : platformDefault)
    }

    /// What every public initializer comes to. With the platform's default mode, the waits
    /// between retries and the cache's clock replaceable: for tests.
    init(
        mode named: Mode? = nil,
        platformDefault: Mode = .platformDefault,
        apiKey source: APIKeySource = .environment,
        publishableKey: String? = nil,
        publishableKeyProvider: PublishableKeyProvider? = nil,
        deviceKey: DeviceKey? = nil,
        model: String? = nil,
        baseURL: URL,
        timeout: Duration,
        maxRetries: Int,
        cache: CacheOptions?,
        store: (any CacheStore)? = nil,
        cacheTimeout: Duration = DetoxifyClient.defaultCacheTimeout,
        onCacheError: CacheErrorHandler? = nil,
        splitLongTexts: Bool = true,
        session: URLSession,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        now: @escaping @Sendable () -> Duration
    ) {
        precondition(timeout > .zero, "timeout must be more than zero.")
        precondition(maxRetries >= 0, "maxRetries must be 0 or more.")
        precondition(cacheTimeout > .zero, "cacheTimeout must be more than zero.")
        let mode = Self.mode(
            named: named,
            hasPublishableKey: publishableKey != nil || publishableKeyProvider != nil,
            platformDefault: platformDefault)
        let given: String? =
            switch source {
            // Read only in server mode: an app must not pick up a key from the environment it
            // happens to be started in.
            case .environment: mode == .server ? DetoxifyClient.environmentAPIKey : nil
            case .given(let key): key
            }
        // An empty key, as an unset-but-exported variable gives, means no key rather than a
        // key the API will refuse.
        let apiKey = given.flatMap { $0.isEmpty ? nil : $0 }
        var problem: DetoxifyError?
        var fixedKey: String?
        switch mode {
        case .client:
            if apiKey != nil {
                problem = .configuration(
                    "An API key must not be used in client mode: anyone using the app could "
                        + "read it. Mint a publishable key on your server (createPublishableKey) "
                        + "and pass it as publishableKey.")
            } else if let publishableKey {
                do { fixedKey = try checkedPublishableKey(publishableKey) } catch {
                    problem = error
                }
            }
        case .server:
            if apiKey?.hasPrefix("dtxp_") == true {
                problem = .configuration(
                    "A publishable key is for client mode: pass it as publishableKey.")
            } else if publishableKey != nil || publishableKeyProvider != nil || deviceKey != nil {
                problem = .configuration(
                    "publishableKey and deviceKey are for client mode, not mode: .server.")
            }
        }
        if problem == nil, model?.isEmpty == true { problem = Self.emptyModel }
        // A refused client holds no key at all, so nothing can send one by mistake.
        let usable = problem == nil
        self.mode = mode
        misconfiguration = problem
        self.apiKey = usable && mode == .server ? apiKey : nil
        publishableKeys =
            usable && mode == .client
            ? PublishableKeys(key: fixedKey, provider: publishableKeyProvider) : nil
        self.deviceKey = usable && mode == .client ? deviceKey : nil
        self.model = model
        self.baseURL = baseURL
        self.timeout = timeout
        self.maxRetries = maxRetries
        self.splitLongTexts = splitLongTexts
        self.session = session
        self.sleep = sleep
        // A store replaces the memory cache: results are kept in one place.
        self.cache =
            store == nil ? cache.flatMap { $0.maxSize == 0 ? nil : ResultCache($0, now: now) } : nil
        self.store = store
        self.cacheTimeout = cacheTimeout
        self.onCacheError = onCacheError

        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        endpoint = URL(string: base + "/v1/analyze")!
        publishableKeysEndpoint = URL(string: base + "/v1/publishable-keys")!
        resultsBase = base + "/v1/results/"
    }

    /// Server mode. Mints a publishable key for an app or a browser to call the API with, so
    /// your API key never leaves your server. Send its `key` to the app. Its calls count
    /// against your account exactly as your own do. Minting is free.
    ///
    /// - Parameters:
    ///   - expiresIn: How long the key works, in whole seconds from 60 seconds to 24 hours.
    ///     Default an hour.
    ///   - allowedOrigins: Origins the key may be used from, such as
    ///     `https://app.example.com` or `https://*.example.com`. Browsers enforce this; a
    ///     program can send any origin, so also keep the key short-lived or capped.
    ///   - deviceKey: Locks the key to one device: the `thumbprint` of the `DeviceKey` it made.
    ///   - maxUnits: The most units the key may use in its life.
    ///   - label: Your own name for whoever the key is for, shown beside its usage. No
    ///     personal data.
    /// - Throws: As `analyze(_:model:)` does; with code `invalid_configuration` in client mode or
    ///   without an API key.
    public func createPublishableKey(
        expiresIn: Duration? = nil,
        allowedOrigins: [String]? = nil,
        deviceKey: String? = nil,
        maxUnits: Int? = nil,
        label: String? = nil
    ) async throws -> PublishableKey {
        if let misconfiguration { throw misconfiguration }
        guard mode == .server else {
            throw DetoxifyError.configuration(
                "A client in client mode cannot mint publishable keys: do it on your server.")
        }
        guard apiKey != nil else {
            throw DetoxifyError.configuration("Minting a publishable key needs your API key.")
        }

        // Only what was asked for, so the API's own defaults apply to the rest.
        var body: [String: Any] = [:]
        if let expiresIn { body["expires_in"] = Int(expiresIn.components.seconds) }
        if let allowedOrigins { body["allowed_origins"] = allowedOrigins }
        if let deviceKey { body["device_key"] = deviceKey }
        if let maxUnits { body["max_units"] = maxUnits }
        if let label { body["label"] = label }

        return try await call(
            APIRequest(
                method: "POST", url: publishableKeysEndpoint,
                body: try JSONSerialization.data(withJSONObject: body), ok: 200),
            read: Self.readPublishableKey)
    }

    /// Server mode. Hands a text over to be scored later, and returns at once with the id its
    /// result will have. When it is scored, the webhooks of `environment` are each sent the
    /// result (check a delivery with `DetoxifyClient.verifyWebhook`); `getResult(_:)` and
    /// `waitForResult(_:timeout:)` fetch it by the id. Needs a paid plan. Costs what `analyze`
    /// costs, once it is scored.
    ///
    /// The text is sent whole: one longer than the model takes is refused by the API
    /// (`.invalidRequest`). Use `submitLarge(_:environment:model:)` for those. Nothing is read
    /// from or kept in the cache.
    ///
    /// - Parameters:
    ///   - environment: One of your account's environments (`production`, say): the webhooks
    ///     you gave that environment in the console are the ones sent the result.
    ///   - model: The model to score this text with, in place of the client's.
    /// - Throws: As `analyze(_:model:)` does; with code `invalid_configuration` in client mode
    ///   or with an empty `environment`, before anything is sent.
    public func submit(_ text: String, environment: String, model: String? = nil) async throws
        -> Submission
    {
        let model = try submitting(environment: environment, model: model)
        return try await submitOne(text, environment: environment, model: model)
    }

    /// `submit` for a text of any length: a text longer than the model takes is sent in
    /// segments, cut as `analyze` cuts it (whatever `splitLongTexts` says), and each segment
    /// is a submission of its own, with its own id and its own delivery. One submission per
    /// segment, in order; always an array.
    ///
    /// Segments are sent one after another. The first error is thrown and nothing more is
    /// sent, but the segments already taken stay taken: they are scored, charged and
    /// delivered.
    ///
    /// - Throws: As `submit(_:environment:model:)` does.
    public func submitLarge(_ text: String, environment: String, model: String? = nil)
        async throws -> [Submission]
    {
        let model = try submitting(environment: environment, model: model)
        var submissions: [Submission] = []
        for segment in segments(of: text, limit: Self.maxTextLength(for: model)) {
            submissions.append(
                try await submitOne(segment, environment: environment, model: model))
        }
        return submissions
    }

    /// Server mode. The result of an asynchronous call, by the id `submit` answered with:
    /// `.pending`, `.completed` with the scores, or `.failed` with why. A failed result is
    /// returned, not thrown. Free.
    ///
    /// - Throws: As `analyze(_:model:)` does. An id that is not yours, or is no longer kept
    ///   (three days after your last call for it), is a `DetoxifyError` with code `not_found`.
    ///   With code `invalid_configuration` in client mode or with an empty `id`, before
    ///   anything is sent.
    public func getResult(_ id: String) async throws -> AsyncResult {
        try serverOnly("fetch a result")
        guard !id.isEmpty, let url = URL(string: resultsBase + Self.pathSegment(id)) else {
            throw DetoxifyError.configuration("getResult takes the result's id.")
        }
        return try await call(APIRequest(method: "GET", url: url, body: nil, ok: 200)) {
            try? JSONDecoder().decode(AsyncResult.self, from: $0)
        }
    }

    /// How long `waitForResult(_:timeout:)` waits for a result unless told otherwise.
    public static let defaultWaitTimeout = Duration.seconds(60)

    /// Server mode. Asks for a result until it is no longer pending, and returns it:
    /// `.completed` or `.failed`. It asks at once, then after half a second, then after twice
    /// as long each time up to five seconds.
    ///
    /// - Parameter timeout: How long the waits between asks may add up to. Default 60 seconds.
    /// - Throws: As `getResult(_:)` does. If the waits would add up to more than `timeout`, a
    ///   `DetoxifyError` with code `wait_timeout`: the result may still come, so ask again
    ///   later or rely on your webhook. `CancellationError` if the calling task is cancelled,
    ///   which also cancels the wait between asks.
    public func waitForResult(
        _ id: String, timeout: Duration = DetoxifyClient.defaultWaitTimeout
    ) async throws -> AsyncResult {
        var waited = Duration.zero
        var wait = Self.firstWait
        while true {
            let result = try await getResult(id)
            if case .pending = result {} else { return result }
            guard waited + wait <= timeout else {
                throw DetoxifyError(
                    kind: .other, code: "wait_timeout", status: nil,
                    message: "The result was still pending after \(Self.seconds(waited)) "
                        + "seconds of waiting.")
            }
            try Task.checkCancellation()
            try await sleep(wait)
            try Task.checkCancellation()
            waited += wait
            wait = min(wait * 2, Self.longestWait)
        }
    }

    /// The waits between `waitForResult`'s asks: half a second, doubling, never over five.
    private static let firstWait = Duration.milliseconds(500)
    private static let longestWait = Duration.seconds(5)

    /// A wait in seconds, for a message: "7.5", and "60" for a whole number of them.
    private static func seconds(_ duration: Duration) -> String {
        let seconds = duration.timeInterval
        return seconds == seconds.rounded() ? "\(Int(seconds))" : "\(seconds)"
    }

    /// What `submit` and `submitLarge` check before sending anything. Returns the model in
    /// force: the call's, else the client's, else none.
    private func submitting(environment: String, model: String?) throws -> String? {
        try serverOnly("make an asynchronous call")
        guard !environment.isEmpty else {
            throw DetoxifyError.configuration(
                "submit takes the environment whose webhooks get the result, such as "
                    + "\"production\".")
        }
        if model?.isEmpty == true { throw Self.emptyModel }
        return model ?? self.model
    }

    private func submitOne(_ text: String, environment: String, model: String?) async throws
        -> Submission
    {
        var body = ["text": text, "environment": environment]
        if let model { body["model"] = model }
        // A 202: taken, to be answered later. Scores at once (a 200) are not what was asked
        // for.
        return try await call(
            APIRequest(method: "POST", url: endpoint, body: try JSONEncoder().encode(body), ok: 202)
        ) { try? JSONDecoder().decode(Submission.self, from: $0) }
    }

    /// Asynchronous calls and their results are a server's: the API refuses a publishable
    /// key for them, so a client in client mode says so before sending anything.
    private func serverOnly(_ what: String) throws {
        if let misconfiguration { throw misconfiguration }
        guard mode == .server else {
            throw DetoxifyError.configuration(
                "A client in client mode cannot \(what): do it on your server, with your API "
                    + "key.")
        }
    }

    /// An id as one segment of a path, whatever it holds: every byte but letters, digits and
    /// `-._~` percent-encoded, so no id can name another path.
    static func pathSegment(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Scores one piece of text.
    ///
    /// A text too long for one request is sent in segments (see `splitLongTexts`), and each
    /// score is the highest among them: a text is as toxic as its worst part. Use
    /// `analyzeSegments(_:model:)` for each segment's own scores.
    ///
    /// - Parameter model: The model to score this text with, in place of the client's.
    /// - Throws: `DetoxifyError`, or `CancellationError` if the calling task is cancelled
    ///   (which also cancels any wait before a retry).
    public func analyze(_ text: String, model: String? = nil) async throws -> AnalyzeResult {
        let results = try await analyzeSegments(text, model: model)
        var result = results[0]
        for other in results.dropFirst() { result.scores.raise(to: other.scores) }
        return result
    }

    /// Scores a text segment by segment: one result for each segment it was sent in, in
    /// order. Always an array, of one result when the text fits in one request (or
    /// `splitLongTexts` is off). Segments are sent one after another; the first error is
    /// thrown and nothing more is sent.
    ///
    /// - Parameter model: The model to score this text with, in place of the client's.
    /// - Throws: As `analyze(_:model:)` does.
    public func analyzeSegments(_ text: String, model: String? = nil) async throws
        -> [AnalyzeResult]
    {
        if model?.isEmpty == true { throw misconfiguration ?? Self.emptyModel }
        let model = model ?? self.model
        let limit = Self.maxTextLength(for: model)
        var results: [AnalyzeResult] = []
        for segment in splitLongTexts ? segments(of: text, limit: limit) : [text] {
            results.append(try await analyzeOne(segment, model: model))
        }
        return results
    }

    /// A model is named or left out; a name that is empty is a mistake in the setup.
    private static let emptyModel = DetoxifyError.configuration(
        "model must be the name of a model, such as \"textdetox\", or nil for the default.")

    /// One request's worth of text: from the cache, or from the API with retries.
    private func analyzeOne(_ text: String, model: String?) async throws -> AnalyzeResult {
        guard let store else {
            if let cached = await cache?.result(for: text, model: model) { return cached }
            let result = try await fetch(text, model: model)
            await cache?.store(result, for: text, model: model)
            return result
        }
        // A store is shared, so it may hold what another client fetched: a client set up in
        // a way it refuses must refuse before reading it, not only before sending.
        if let misconfiguration { throw misconfiguration }
        let key = Self.cacheKey(baseURL: baseURL, text: text, model: model)
        let kept = await storeCall(.get) { try await store.get(key) }
        // Anything that is not a result is a miss, and is replaced below.
        if let value = kept ?? nil, let cached = Self.decodeCached(value) { return cached }
        let result = try await fetch(text, model: model)
        if let value = try? Self.encodeCached(result) {
            // Waited for, up to the limit, so the result is kept by the time the caller has it.
            _ = await storeCall(.set) {
                try await store.set(key, value: value, ttlSeconds: Self.cacheTTLSeconds)
            }
        }
        return result
    }

    private func fetch(_ text: String, model: String?) async throws -> AnalyzeResult {
        // No model named is no `model` sent: the request it always was.
        let body = model.map { ["text": text, "model": $0] } ?? ["text": text]
        return try await call(
            APIRequest(method: "POST", url: endpoint, body: try JSONEncoder().encode(body), ok: 200)
        ) { try? JSONDecoder().decode(AnalyzeResult.self, from: $0) }
    }

    private func storeCall<T: Sendable>(
        _ operation: CacheOperation, _ call: @escaping @Sendable () async throws -> T
    ) async -> T? {
        await Self.storeCall(operation, timeout: cacheTimeout, onError: onCacheError, call)
    }

    /// One call to the API: its attempts, the waits between them, and one change of key.
    private func call<T: Sendable>(_ request: APIRequest, read: (Data) -> T?) async throws -> T {
        if let misconfiguration { throw misconfiguration }
        var refreshed = false
        var retry = 0
        while true {
            let credential =
                mode == .server ? apiKey : try await publishableKeys?.current()
            switch try await attempt(request, credential: credential, read: read) {
            case .success(let result):
                return result
            case .failure(let error, let retryable):
                // An expired publishable key is not a failure to wait out: get another and
                // send the request again at once. Once for each call, so a server handing out
                // dead keys ends in its error, not in a loop.
                if error.code == "publishable_key_expired", !refreshed, let credential,
                    let publishableKeys, publishableKeys.canFetch
                {
                    refreshed = true
                    try await publishableKeys.replace(credential)
                    continue
                }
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

    private enum Outcome<T: Sendable> {
        case success(T)
        case failure(DetoxifyError, retryable: Bool)
    }

    /// One request to the API: what is sent, and the status that is its answer.
    private struct APIRequest: Sendable {
        var method: String
        var url: URL
        var body: Data?
        var ok: Int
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

    private func attempt<T: Sendable>(
        _ call: APIRequest, credential: String?, read: (Data) -> T?
    ) async throws -> Outcome<T> {
        try Task.checkCancellation()
        var request = URLRequest(url: call.url)
        request.httpMethod = call.method
        request.httpBody = call.body
        // A backstop only: URLSession's own timeout is reset by every byte that arrives, so
        // the race below is what bounds the whole attempt. It is whole seconds, and later
        // than the race: off Apple's platforms URLSession counts its timeout in whole
        // seconds, rounding down, so one of less than a second failed the attempt at once,
        // before the request had been sent.
        request.timeoutInterval = timeout.timeInterval.rounded(.up) + 1
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if call.body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let credential {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            // Signed before the attempt's timer starts: it is ours to do, not the API's to
            // answer. What the device key's signing throws is the call's error, unchanged.
            if let deviceKey {
                request.setValue(
                    try await deviceKey.proof(
                        method: call.method, url: call.url, publishableKey: credential),
                    forHTTPHeaderField: "DPoP")
            }
        }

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
        // The one status that is this call's answer. Any other 2xx is not: scores in answer
        // to `submit`, or a 202 in answer to `analyze`, is "unexpected" below.
        if response.status == call.ok {
            if let result = read(response.body) { return .success(result) }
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

    /// The minted key, or nil if the body is not one.
    private static func readPublishableKey(_ body: Data) -> PublishableKey? {
        guard
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let id = json["id"] as? String,
            let key = json["publishable_key"] as? String,
            let expiresAt = json["expires_at"] as? String
        else { return nil }
        return PublishableKey(
            id: id,
            key: key,
            expiresAt: expiresAt,
            allowedOrigins: (json["allowed_origins"] as? [Any])?.compactMap { $0 as? String },
            deviceKey: json["device_key"] as? String,
            maxUnits: json["max_units"] as? Int,
            label: json["label"] as? String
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

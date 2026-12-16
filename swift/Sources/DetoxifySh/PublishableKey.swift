/// Where a client runs.
public enum Mode: Sendable, Hashable {
    /// On your server, with your API key.
    case server
    /// In an app on someone's device, where an API key must never be, with a publishable key
    /// your server minted.
    case client

    /// The mode of a client made without naming one and without a publishable key: `.client`
    /// on iOS, tvOS, watchOS and visionOS, where the code can only be in an app on someone's
    /// device, and `.server` everywhere else (macOS, Linux), where it may be your server.
    /// Giving a client a publishable key means client mode on every platform, and a `mode:`
    /// you name always wins.
    public static var platformDefault: Mode {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
            .client
        #else
            .server
        #endif
    }
}

/// How a client in client mode gets a publishable key: usually a request to a route on your
/// own server that calls `createPublishableKey`. Called before the first request that needs a
/// key, and again when the API says the key has expired. Calls made together share one fetch.
/// What it throws is thrown by the call that needed the key, unchanged.
public typealias PublishableKeyProvider = @Sendable () async throws -> String

/// A `PublishableKeyProvider` for keys locked to the device: it is given the device's key,
/// the same one every time, and sends its `thumbprint` to your server, which passes it to
/// `createPublishableKey(deviceKey:)`. The client signs every request with that device key.
public typealias DevicePublishableKeyProvider = @Sendable (DeviceKey) async throws -> String

/// A publishable key, as `DetoxifyClient.createPublishableKey` returns it.
public struct PublishableKey: Sendable, Hashable {
    /// The key's id, which its usage is listed under. Not a credential.
    public var id: String
    /// The key itself (`dtxp_…`): what you send to the app.
    public var key: String
    /// When it stops working, ISO 8601, as the API wrote it.
    public var expiresAt: String
    /// The origins it may be used from, or nil if it is not locked to any.
    public var allowedOrigins: [String]?
    /// The thumbprint of the device key it is locked to, or nil.
    public var deviceKey: String?
    /// The most units it may use in its life, or nil for no cap of its own.
    public var maxUnits: Int?
    public var label: String?

    public init(
        id: String,
        key: String,
        expiresAt: String,
        allowedOrigins: [String]? = nil,
        deviceKey: String? = nil,
        maxUnits: Int? = nil,
        label: String? = nil
    ) {
        self.id = id
        self.key = key
        self.expiresAt = expiresAt
        self.allowedOrigins = allowedOrigins
        self.deviceKey = deviceKey
        self.maxUnits = maxUnits
        self.label = label
    }
}

/// A publishable key as given or fetched, or the reason it cannot be one. The key is never
/// part of the error.
func checkedPublishableKey(_ key: String) throws(DetoxifyError) -> String {
    if key.isEmpty { throw .configuration("The publishable key must not be empty.") }
    if key.hasPrefix("dtx_") {
        throw .configuration(
            "That is an API key, not a publishable key. An API key must never reach an app or a "
                + "browser: have your server mint a publishable key (createPublishableKey) and "
                + "send that.")
    }
    return key
}

/// A client-mode client's publishable key: the one in use, and how to get another.
actor PublishableKeys {
    private var key: String?
    private let provider: PublishableKeyProvider?
    private var fetching: Task<String, any Error>?

    init(key: String?, provider: PublishableKeyProvider?) {
        self.key = key
        self.provider = provider
    }

    /// Whether an expired key can be replaced.
    nonisolated var canFetch: Bool { provider != nil }

    /// The key to send, fetched if there is none yet; nil when there is none to be had.
    func current() async throws -> String? {
        if let key { return key }
        return provider == nil ? nil : try await fetch()
    }

    /// Fetches a key to replace `stale`, unless a call in flight beside this one already has.
    func replace(_ stale: String) async throws {
        if key == stale { key = nil }
        if key == nil { _ = try await fetch() }
    }

    /// Asks the provider for a key. Calls in flight together share one fetch.
    private func fetch() async throws -> String {
        if let fetching { return try await fetching.value }
        guard let provider else { preconditionFailure("fetch() needs a provider.") }
        // A task of its own, not the caller's: it is shared, so one caller's cancellation must
        // not fail the others. It runs on this actor, so it starts only once `fetching` is set.
        let task = Task {
            // Cleared whatever happens: a failed fetch is not kept, and the next call asks again.
            defer { fetching = nil }
            let fetched = try checkedPublishableKey(try await provider())
            key = fetched
            return fetched
        }
        fetching = task
        return try await task.value
    }
}

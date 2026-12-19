import Foundation

/// Anything the API refused, or that went wrong reaching it. Every error `analyze(_:model:)` throws
/// is a `DetoxifyError`, except a `CancellationError` when the caller's task was cancelled.
///
/// Branch on `kind` for one kind of problem, or on `code`. `code` is the API's stable error
/// code, a string so that a code newer than this client still arrives (as `.other`);
/// `unexpected_response` when the answer was not the API's; `invalid_configuration` when the
/// client was set up in a way it refuses (an API key in client mode, say), which is found
/// before anything is sent; `invalid_webhook` when `DetoxifyClient.verifyWebhook` finds a
/// delivery is not genuine; `wait_timeout` when `waitForResult` ran out of time; nil for a
/// network problem. `message` is for people and may change.
///
/// One struct with a `kind`, rather than a type per kind, because that is how Swift code
/// matches errors: `catch let error as DetoxifyError where error.kind == .quotaExceeded`.
public struct DetoxifyError: Error, Sendable, CustomStringConvertible {
    public enum Kind: Sendable, Hashable, CaseIterable {
        /// The text is empty or too long (`invalid_request`, `payload_too_large`).
        case invalidRequest
        /// The key was not accepted (`unauthorized`), or a publishable key has expired
        /// (`publishable_key_expired`): fetch a new one from your server.
        case authentication
        /// The key is genuine and may not be used this way (`key_not_allowed`): a publishable
        /// key from an origin or device it is not locked to, or used for anything but analyzing.
        /// Or the account's plan does not have what was asked for: a model
        /// (`model_not_allowed`), or an asynchronous call (`plan_required`). `helpURL` says
        /// where to get it.
        case permissionDenied
        /// The free plan's month (`quota_exceeded`), the day's calls without a key
        /// (`anonymous_quota_exceeded`) or the units a publishable key was given
        /// (`publishable_key_exhausted`) are used up. `helpURL` says where to get more, when
        /// there is somewhere.
        case quotaExceeded
        /// Unpaid usage must be paid first (`account_suspended`). See `helpURL`.
        case accountSuspended
        /// Too many requests in a short time (`rate_limited`). Retried automatically first.
        case rateLimit
        /// The service could not answer right now. Retried automatically first, except
        /// `internal_error`.
        case serviceUnavailable
        /// The API could not be reached, or did not answer in time. Retried automatically first.
        case network
        /// Anything else: a code this client does not know, `unexpected_response`,
        /// `invalid_configuration`, `invalid_webhook` or `wait_timeout`.
        case other
    }

    /// One problem with one field of a request, on `invalid_request`.
    public struct Detail: Sendable, Hashable {
        public var path: String
        public var message: String

        public init(path: String, message: String) {
            self.path = path
            self.message = message
        }
    }

    public let kind: Kind
    /// The API's error code; `unexpected_response` if the answer was not the API's;
    /// `invalid_configuration` if the client was set up in a way it refuses; `invalid_webhook`
    /// and `wait_timeout` from `verifyWebhook` and `waitForResult`; nil for a network problem.
    public let code: String?
    /// The HTTP status, or nil if no response arrived.
    public let status: Int?
    /// For people; it may change. Branch on `kind` or `code` instead.
    public let message: String
    /// Per-field problems, on `invalid_request`.
    public let details: [Detail]?
    /// Where a person can resolve it: subscribe, pay or sign up. On quota and suspension.
    public let helpURL: URL?
    /// How long the API asked us to wait before trying again, if it said.
    public let retryAfter: Duration?
    /// What failed underneath a `.network` error (a `URLError`, or the timeout).
    public let underlyingError: (any Error)?

    public init(
        kind: Kind,
        code: String?,
        status: Int?,
        message: String,
        details: [Detail]? = nil,
        helpURL: URL? = nil,
        retryAfter: Duration? = nil,
        underlyingError: (any Error)? = nil
    ) {
        self.kind = kind
        self.code = code
        self.status = status
        self.message = message
        self.details = details
        self.helpURL = helpURL
        self.retryAfter = retryAfter
        self.underlyingError = underlyingError
    }

    /// The kind for an API error code. A code not listed here is `.other`.
    static func kind(for code: String) -> Kind {
        switch code {
        case "invalid_request", "payload_too_large": .invalidRequest
        case "unauthorized", "publishable_key_expired": .authentication
        case "key_not_allowed", "model_not_allowed", "plan_required": .permissionDenied
        case "quota_exceeded", "anonymous_quota_exceeded", "publishable_key_exhausted":
            .quotaExceeded
        case "account_suspended": .accountSuspended
        case "rate_limited": .rateLimit
        case "internal_error", "analysis_failed", "overloaded", "auth_unavailable",
            "metering_unavailable", "analysis_timeout":
            .serviceUnavailable
        default: .other
        }
    }

    /// A mistake in how the client was set up, found before anything is sent. `message` is
    /// our own words only: a refused key is never part of it.
    static func configuration(_ message: String) -> DetoxifyError {
        DetoxifyError(kind: .other, code: "invalid_configuration", status: nil, message: message)
    }

    // Built only from what the API answered and our own words. The request (and so the key)
    // is never part of it; a URLError's own description, which names the URL, is left to
    // `underlyingError`.
    public var description: String {
        var parts: [String] = []
        if let code { parts.append(code) }
        if let status { parts.append("HTTP \(status)") }
        let context = parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
        return "DetoxifyError.\(kind)\(context): \(message)"
    }
}

extension DetoxifyError: LocalizedError {
    public var errorDescription: String? { description }
}

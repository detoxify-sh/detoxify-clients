using System;
using System.Collections.Generic;

namespace DetoxifySh
{
    /// <summary>
    /// Anything the API refused, or that went wrong reaching it. Catch this to catch everything the
    /// client throws; catch a subclass for one kind of problem.
    /// </summary>
    /// <remarks>
    /// <see cref="Code"/> is the API's stable error code (a string, so a code newer than this
    /// client still arrives); <c>"unexpected_response"</c> when the answer was not the API's;
    /// <c>"invalid_configuration"</c> when the client was set up in a way it refuses (an API key in
    /// client mode, say), which is found before anything is sent; <c>"invalid_webhook"</c> for a
    /// webhook delivery that is not genuine and <c>"wait_timeout"</c> for a result still pending
    /// when the wait for it ended, neither of which has a status; null for a network problem.
    /// The message is for people and may change: branch on the code or the type, not on it.
    /// </remarks>
    public class DetoxifyException : Exception
    {
        /// <summary>Creates the exception.</summary>
        public DetoxifyException(
            string message,
            string? code,
            int? status,
            IReadOnlyList<ErrorDetail>? details = null,
            string? helpUrl = null,
            int? retryAfter = null,
            Exception? innerException = null)
            : base(message, innerException)
        {
            Code = code;
            Status = status;
            Details = details;
            HelpUrl = helpUrl;
            RetryAfter = retryAfter;
        }

        /// <summary>The API's error code, or null for a network problem.</summary>
        public string? Code { get; }

        /// <summary>The HTTP status, or null if no response arrived.</summary>
        public int? Status { get; }

        /// <summary>Per-field problems, on <c>invalid_request</c>.</summary>
        public IReadOnlyList<ErrorDetail>? Details { get; }

        /// <summary>Where a person can resolve it: subscribe, pay, or sign up.</summary>
        public string? HelpUrl { get; }

        /// <summary>Seconds the API asked us to wait before trying again, if it said.</summary>
        public int? RetryAfter { get; }

        /// <summary>A mistake in how the client was set up, found before anything is sent.</summary>
        internal static DetoxifyException Configuration(string message) =>
            new DetoxifyException(message, "invalid_configuration", null);
    }

    /// <summary>The request was not valid (<c>invalid_request</c>), or the text too long (<c>payload_too_large</c>).</summary>
    public class InvalidRequestException : DetoxifyException
    {
        /// <summary>Creates the exception.</summary>
        public InvalidRequestException(string message, string? code, int? status, IReadOnlyList<ErrorDetail>? details = null, string? helpUrl = null, int? retryAfter = null, Exception? innerException = null)
            : base(message, code, status, details, helpUrl, retryAfter, innerException) { }
    }

    /// <summary>
    /// The key was not accepted (<c>unauthorized</c>), or a publishable key has expired
    /// (<c>publishable_key_expired</c>): fetch a new one from your server.
    /// </summary>
    public class AuthenticationException : DetoxifyException
    {
        /// <summary>Creates the exception.</summary>
        public AuthenticationException(string message, string? code, int? status, IReadOnlyList<ErrorDetail>? details = null, string? helpUrl = null, int? retryAfter = null, Exception? innerException = null)
            : base(message, code, status, details, helpUrl, retryAfter, innerException) { }
    }

    /// <summary>
    /// The key is genuine and may not be used this way (<c>key_not_allowed</c>): a publishable key
    /// from an origin or device it is not locked to, or used for anything but analyzing. Or the
    /// plan does not include what was asked for: a model (<c>model_not_allowed</c>) or an
    /// asynchronous call (<c>plan_required</c>).
    /// </summary>
    public class PermissionDeniedException : DetoxifyException
    {
        /// <summary>Creates the exception.</summary>
        public PermissionDeniedException(string message, string? code, int? status, IReadOnlyList<ErrorDetail>? details = null, string? helpUrl = null, int? retryAfter = null, Exception? innerException = null)
            : base(message, code, status, details, helpUrl, retryAfter, innerException) { }
    }

    /// <summary>
    /// The allowance is used up: the free plan's month (<c>quota_exceeded</c>), the day's calls
    /// without a key (<c>anonymous_quota_exceeded</c>), or the units a publishable key was given
    /// (<c>publishable_key_exhausted</c>). <see cref="DetoxifyException.HelpUrl"/> says where to get
    /// more, when there is somewhere.
    /// </summary>
    public class QuotaExceededException : DetoxifyException
    {
        /// <summary>Creates the exception.</summary>
        public QuotaExceededException(string message, string? code, int? status, IReadOnlyList<ErrorDetail>? details = null, string? helpUrl = null, int? retryAfter = null, Exception? innerException = null)
            : base(message, code, status, details, helpUrl, retryAfter, innerException) { }
    }

    /// <summary>The account is suspended until its unpaid usage is paid. See <see cref="DetoxifyException.HelpUrl"/>.</summary>
    public class AccountSuspendedException : DetoxifyException
    {
        /// <summary>Creates the exception.</summary>
        public AccountSuspendedException(string message, string? code, int? status, IReadOnlyList<ErrorDetail>? details = null, string? helpUrl = null, int? retryAfter = null, Exception? innerException = null)
            : base(message, code, status, details, helpUrl, retryAfter, innerException) { }
    }

    /// <summary>Too many requests in a short time. Retried automatically first.</summary>
    public class RateLimitException : DetoxifyException
    {
        /// <summary>Creates the exception.</summary>
        public RateLimitException(string message, string? code, int? status, IReadOnlyList<ErrorDetail>? details = null, string? helpUrl = null, int? retryAfter = null, Exception? innerException = null)
            : base(message, code, status, details, helpUrl, retryAfter, innerException) { }
    }

    /// <summary>The service could not answer right now. Retried automatically first, except <c>internal_error</c>.</summary>
    public class ServiceUnavailableException : DetoxifyException
    {
        /// <summary>Creates the exception.</summary>
        public ServiceUnavailableException(string message, string? code, int? status, IReadOnlyList<ErrorDetail>? details = null, string? helpUrl = null, int? retryAfter = null, Exception? innerException = null)
            : base(message, code, status, details, helpUrl, retryAfter, innerException) { }
    }

    /// <summary>The API could not be reached, or did not answer in time. Retried automatically first.</summary>
    public class NetworkException : DetoxifyException
    {
        /// <summary>Creates the exception.</summary>
        public NetworkException(string message, string? code, int? status, IReadOnlyList<ErrorDetail>? details = null, string? helpUrl = null, int? retryAfter = null, Exception? innerException = null)
            : base(message, code, status, details, helpUrl, retryAfter, innerException) { }
    }
}

use std::fmt;
use std::time::Duration;

use serde::{Deserialize, Serialize};

/// Anything the API refused, or that went wrong reaching it.
///
/// Match a variant to handle one kind of problem, or use the accessors for what every kind
/// carries. `Api` is any other error the API answered with, including codes newer than this
/// client and `unexpected_response` (an answer that was not the API's, such as a proxy's page),
/// and `invalid_configuration`: a client set up in a way it refuses (an API key in client
/// mode, say), found before anything is sent. So are the two other codes that are the client's
/// own and have no status: `wait_timeout` (a result still pending when `wait_for_result` gave
/// up) and `invalid_webhook` (a delivery [`verify_webhook`](crate::verify_webhook) refused).
///
/// ```no_run
/// # async fn run(detoxify: detoxify_sh::Detoxify) -> Result<(), detoxify_sh::Error> {
/// match detoxify.analyze("hello").await {
///     Ok(result) => println!("{}", result.scores.toxicity),
///     Err(detoxify_sh::Error::QuotaExceeded(error)) => {
///         println!("More at {}", error.help_url().unwrap_or_default())
///     }
///     Err(error) => return Err(error),
/// }
/// # Ok(())
/// # }
/// ```
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum Error {
    /// The request was not valid (`invalid_request`), or the text too long
    /// (`payload_too_large`).
    #[error(transparent)]
    InvalidRequest(ApiError),
    /// The key was not accepted (`unauthorized`), or a publishable key has expired
    /// (`publishable_key_expired`): fetch a new one from your server.
    #[error(transparent)]
    Authentication(ApiError),
    /// The key is genuine and may not be used this way (`key_not_allowed`): a publishable key
    /// from an origin or device it is not locked to, or used for anything but analyzing. Or
    /// the account's plan does not include the model named (`model_not_allowed`), or
    /// asynchronous calls (`plan_required`).
    #[error(transparent)]
    PermissionDenied(ApiError),
    /// The allowance is used up: the free plan's month (`quota_exceeded`), the day's calls
    /// without a key (`anonymous_quota_exceeded`), or the units a publishable key was given
    /// (`publishable_key_exhausted`). `help_url` says where to get more, when there is
    /// somewhere.
    #[error(transparent)]
    QuotaExceeded(ApiError),
    /// The account is suspended until its unpaid usage is paid (`account_suspended`).
    #[error(transparent)]
    AccountSuspended(ApiError),
    /// Too many requests in a short time (`rate_limited`). Retried automatically first.
    #[error(transparent)]
    RateLimit(ApiError),
    /// The service could not answer right now. Retried automatically first, except
    /// `internal_error`.
    #[error(transparent)]
    ServiceUnavailable(ApiError),
    /// The API could not be reached, or did not answer in time. Retried automatically first.
    #[error(transparent)]
    Network(NetworkError),
    /// What your own code returned: the function that fetches a publishable key
    /// (`publishable_key_fn`), or a device key's signer. Nothing was sent.
    #[error(transparent)]
    Callback(CallbackError),
    /// Any other error: a code this client does not know (`not_found`, say),
    /// `unexpected_response`, or one of the client's own, which have no HTTP status:
    /// `invalid_configuration` (nothing was sent), `wait_timeout` and `invalid_webhook`.
    #[error(transparent)]
    Api(ApiError),
}

impl Error {
    /// The error for an API error code, as the right variant.
    pub(crate) fn from_api(error: ApiError) -> Self {
        match error.code.as_str() {
            "invalid_request" | "payload_too_large" => Self::InvalidRequest(error),
            "unauthorized" | "publishable_key_expired" => Self::Authentication(error),
            "key_not_allowed" | "model_not_allowed" | "plan_required" => {
                Self::PermissionDenied(error)
            }
            "quota_exceeded" | "anonymous_quota_exceeded" | "publishable_key_exhausted" => {
                Self::QuotaExceeded(error)
            }
            "account_suspended" => Self::AccountSuspended(error),
            "rate_limited" => Self::RateLimit(error),
            "overloaded"
            | "auth_unavailable"
            | "metering_unavailable"
            | "analysis_failed"
            | "analysis_timeout"
            | "internal_error" => Self::ServiceUnavailable(error),
            _ => Self::Api(error),
        }
    }

    /// A mistake in how the client was set up, found before anything is sent. The message is
    /// fixed text: a refused key is never repeated in it.
    pub(crate) fn configuration(message: impl Into<String>) -> Self {
        Self::local("invalid_configuration", message)
    }

    /// A result that was still pending when `wait_for_result` had waited as long as it may.
    pub(crate) fn wait_timeout(message: impl Into<String>) -> Self {
        Self::local("wait_timeout", message)
    }

    /// A webhook delivery that is not genuine, or not an event. The message says which check
    /// failed, and never holds the secret or the signature that was expected.
    pub(crate) fn webhook(message: &str) -> Self {
        Self::local(
            "invalid_webhook",
            format!("This is not a genuine webhook delivery: {message}."),
        )
    }

    /// One of the client's own errors, which no response carried: a code and no status.
    fn local(code: &str, message: impl Into<String>) -> Self {
        Self::Api(ApiError {
            code: code.to_string(),
            status: NO_STATUS,
            message: message.into(),
            details: None,
            help_url: None,
            retry_after: None,
        })
    }

    /// What the caller's own function returned, passed on as it is.
    pub(crate) fn callback(source: BoxError) -> Self {
        Self::Callback(CallbackError {
            message: source.to_string(),
            source,
        })
    }

    /// The API error, unless this is a network error or came from your own function.
    pub fn api_error(&self) -> Option<&ApiError> {
        match self {
            Self::InvalidRequest(error)
            | Self::Authentication(error)
            | Self::PermissionDenied(error)
            | Self::QuotaExceeded(error)
            | Self::AccountSuspended(error)
            | Self::RateLimit(error)
            | Self::ServiceUnavailable(error)
            | Self::Api(error) => Some(error),
            Self::Network(_) | Self::Callback(_) => None,
        }
    }

    /// The API's stable error code (a string, so a code newer than this client still
    /// arrives); `unexpected_response` when the answer was not the API's;
    /// `invalid_configuration` when the client was set up in a way it refuses; `wait_timeout`
    /// and `invalid_webhook` likewise the client's own; `None` for a network error. Branch on
    /// this or on the variant, not on the message.
    pub fn code(&self) -> Option<&str> {
        self.api_error().map(ApiError::code)
    }

    /// The HTTP status, or `None` if no response arrived.
    pub fn status(&self) -> Option<u16> {
        self.api_error()
            .map(ApiError::status)
            .filter(|&status| status != NO_STATUS)
    }

    /// For people, and it may change.
    pub fn message(&self) -> &str {
        match self {
            Self::Network(error) => error.message(),
            Self::Callback(error) => error.message(),
            _ => self.api_error().map(ApiError::message).unwrap_or_default(),
        }
    }

    /// Per-field problems, on `invalid_request`.
    pub fn details(&self) -> Option<&[ErrorDetail]> {
        self.api_error().and_then(ApiError::details)
    }

    /// Where a person can resolve it: subscribe, pay, or sign up. On quota and suspension.
    pub fn help_url(&self) -> Option<&str> {
        self.api_error().and_then(ApiError::help_url)
    }

    /// How long the API asked us to wait before trying again, if it said.
    pub fn retry_after(&self) -> Option<Duration> {
        self.api_error().and_then(ApiError::retry_after)
    }
}

/// What a function of the caller's, or a cache store, may fail with.
pub type BoxError = Box<dyn std::error::Error + Send + Sync>;

/// The status an `ApiError` holds when no response arrived (`invalid_configuration`,
/// `wait_timeout`, `invalid_webhook`).
const NO_STATUS: u16 = 0;

/// An error the API answered with, or one of the client's own under the same shape
/// (`unexpected_response`, `invalid_configuration`, `wait_timeout`, `invalid_webhook`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApiError {
    pub(crate) code: String,
    pub(crate) status: u16,
    pub(crate) message: String,
    pub(crate) details: Option<Vec<ErrorDetail>>,
    pub(crate) help_url: Option<String>,
    pub(crate) retry_after: Option<Duration>,
}

impl ApiError {
    /// The API's stable error code.
    pub fn code(&self) -> &str {
        &self.code
    }

    /// The HTTP status. 0 for the client's own errors that no response carried
    /// (`invalid_configuration`, `wait_timeout`, `invalid_webhook`); [`Error::status`] says
    /// `None` for those.
    pub fn status(&self) -> u16 {
        self.status
    }

    /// For people, and it may change.
    pub fn message(&self) -> &str {
        &self.message
    }

    /// Per-field problems, on `invalid_request`.
    pub fn details(&self) -> Option<&[ErrorDetail]> {
        self.details.as_deref()
    }

    /// Where a person can resolve it, on quota and suspension.
    pub fn help_url(&self) -> Option<&str> {
        self.help_url.as_deref()
    }

    /// How long the API asked us to wait before trying again, if it said.
    pub fn retry_after(&self) -> Option<Duration> {
        self.retry_after
    }
}

impl fmt::Display for ApiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.status == NO_STATUS {
            write!(f, "{} ({})", self.message, self.code)
        } else {
            write!(f, "{} ({}, HTTP {})", self.message, self.code, self.status)
        }
    }
}

impl std::error::Error for ApiError {}

/// An error from the caller's own code: the function that fetches a publishable key, or a
/// device key's signer. It reads as that error does, and holds it unchanged.
#[derive(Debug)]
pub struct CallbackError {
    message: String,
    source: BoxError,
}

impl CallbackError {
    /// The error's own text.
    pub fn message(&self) -> &str {
        &self.message
    }

    /// The error your function returned. Downcast it to get your own type back.
    pub fn get_ref(&self) -> &(dyn std::error::Error + Send + Sync + 'static) {
        &*self.source
    }

    /// The error your function returned, given back.
    pub fn into_inner(self) -> Box<dyn std::error::Error + Send + Sync> {
        self.source
    }
}

impl fmt::Display for CallbackError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for CallbackError {
    // This stands in for the error it holds, so the chain continues with that error's cause.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        self.source.source()
    }
}

/// One problem with one field of a request, on `invalid_request`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ErrorDetail {
    /// The field, such as `text`.
    pub path: String,
    /// What is wrong with it.
    pub message: String,
}

/// The API could not be reached, or did not answer in time.
#[derive(Debug)]
pub struct NetworkError {
    message: String,
    timed_out: bool,
    // HTTP's own error, kept as the source. It names the URL but never the request's headers,
    // so the key cannot reach it.
    source: Box<dyn std::error::Error + Send + Sync>,
}

impl NetworkError {
    pub(crate) fn new(
        timeout: Duration,
        timed_out: bool,
        source: impl std::error::Error + Send + Sync + 'static,
    ) -> Self {
        let message = if timed_out {
            format!("The API did not answer within {} ms.", timeout.as_millis())
        } else {
            "The API could not be reached.".to_string()
        };

        Self {
            message,
            timed_out,
            source: Box::new(source),
        }
    }

    /// For people, and it may change.
    pub fn message(&self) -> &str {
        &self.message
    }

    /// Whether the attempt ran out of time, rather than failing to connect or being cut off.
    pub fn is_timeout(&self) -> bool {
        self.timed_out
    }
}

impl fmt::Display for NetworkError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for NetworkError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(&*self.source)
    }
}

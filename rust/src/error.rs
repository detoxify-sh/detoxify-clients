use std::fmt;
use std::time::Duration;

use serde::{Deserialize, Serialize};

/// Anything the API refused, or that went wrong reaching it.
///
/// Match a variant to handle one kind of problem, or use the accessors for what every kind
/// carries. `Api` is any other error the API answered with, including codes newer than this
/// client and `unexpected_response` (an answer that was not the API's, such as a proxy's page).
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
    /// The API key was not accepted (`unauthorized`).
    #[error(transparent)]
    Authentication(ApiError),
    /// The allowance is used up: the free plan's month (`quota_exceeded`) or the day's calls
    /// without a key (`anonymous_quota_exceeded`). `help_url` says where to get more.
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
    /// Any other error: a code this client does not know, or `unexpected_response`.
    #[error(transparent)]
    Api(ApiError),
}

impl Error {
    /// The error for an API error code, as the right variant.
    pub(crate) fn from_api(error: ApiError) -> Self {
        match error.code.as_str() {
            "invalid_request" | "payload_too_large" => Self::InvalidRequest(error),
            "unauthorized" => Self::Authentication(error),
            "quota_exceeded" | "anonymous_quota_exceeded" => Self::QuotaExceeded(error),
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

    /// The API error, unless this is a network error.
    pub fn api_error(&self) -> Option<&ApiError> {
        match self {
            Self::InvalidRequest(error)
            | Self::Authentication(error)
            | Self::QuotaExceeded(error)
            | Self::AccountSuspended(error)
            | Self::RateLimit(error)
            | Self::ServiceUnavailable(error)
            | Self::Api(error) => Some(error),
            Self::Network(_) => None,
        }
    }

    /// The API's stable error code (a string, so a code newer than this client still
    /// arrives); `unexpected_response` when the answer was not the API's; `None` for a
    /// network error. Branch on this or on the variant, not on the message.
    pub fn code(&self) -> Option<&str> {
        self.api_error().map(ApiError::code)
    }

    /// The HTTP status, or `None` if no response arrived.
    pub fn status(&self) -> Option<u16> {
        self.api_error().map(ApiError::status)
    }

    /// For people, and it may change.
    pub fn message(&self) -> &str {
        match self {
            Self::Network(error) => error.message(),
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

/// An error the API answered with.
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

    /// The HTTP status.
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
        write!(f, "{} ({}, HTTP {})", self.message, self.code, self.status)
    }
}

impl std::error::Error for ApiError {}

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

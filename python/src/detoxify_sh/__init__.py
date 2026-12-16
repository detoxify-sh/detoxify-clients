"""Client for the Detoxify API: toxicity scores for any text, from one call."""

from ._client import (
    DEFAULT_BASE_URL,
    FROM_ENVIRONMENT,
    AnalyzeResult,
    AsyncDetoxify,
    Detoxify,
    Mode,
    PublishableKey,
    Scores,
)
from ._segments import MAX_TEXT_LENGTH
from ._lru import DEFAULT_CACHE_MAX_AGE, DEFAULT_CACHE_MAX_SIZE, CacheOptions
from ._errors import (
    AccountSuspendedError,
    AuthenticationError,
    DetoxifyError,
    ErrorDetail,
    InvalidRequestError,
    NetworkError,
    PermissionDeniedError,
    QuotaExceededError,
    RateLimitError,
    ServiceUnavailableError,
)
from ._version import __version__

__all__ = [
    "DEFAULT_BASE_URL",
    "DEFAULT_CACHE_MAX_AGE",
    "DEFAULT_CACHE_MAX_SIZE",
    "FROM_ENVIRONMENT",
    "MAX_TEXT_LENGTH",
    "AccountSuspendedError",
    "AnalyzeResult",
    "AsyncDetoxify",
    "AuthenticationError",
    "CacheOptions",
    "Detoxify",
    "DetoxifyError",
    "ErrorDetail",
    "InvalidRequestError",
    "Mode",
    "NetworkError",
    "PermissionDeniedError",
    "PublishableKey",
    "QuotaExceededError",
    "RateLimitError",
    "Scores",
    "ServiceUnavailableError",
    "__version__",
]

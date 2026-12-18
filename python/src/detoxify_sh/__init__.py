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
from ._segments import MAX_TEXT_LENGTH, MAX_TEXT_LENGTHS
from ._lru import DEFAULT_CACHE_MAX_AGE, DEFAULT_CACHE_MAX_SIZE, CacheOptions
from ._store import (
    CACHE_KEY_PREFIX,
    DEFAULT_CACHE_TIMEOUT,
    DEFAULT_CACHE_TTL_SECONDS,
    MODEL_CACHE_KEY_PREFIX,
    AsyncCacheStore,
    CacheErrorHook,
    CacheOperation,
    CacheStore,
    cache_key,
)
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
    "CACHE_KEY_PREFIX",
    "DEFAULT_BASE_URL",
    "DEFAULT_CACHE_MAX_AGE",
    "DEFAULT_CACHE_MAX_SIZE",
    "DEFAULT_CACHE_TIMEOUT",
    "DEFAULT_CACHE_TTL_SECONDS",
    "FROM_ENVIRONMENT",
    "MAX_TEXT_LENGTH",
    "MAX_TEXT_LENGTHS",
    "MODEL_CACHE_KEY_PREFIX",
    "AccountSuspendedError",
    "AnalyzeResult",
    "AsyncCacheStore",
    "AsyncDetoxify",
    "AuthenticationError",
    "CacheErrorHook",
    "CacheOperation",
    "CacheOptions",
    "CacheStore",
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
    "cache_key",
]

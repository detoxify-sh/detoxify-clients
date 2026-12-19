from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class ErrorDetail:
    """One problem with one field of a request, on ``invalid_request``."""

    path: str
    message: str


class DetoxifyError(Exception):
    """Anything the API refused, or that went wrong reaching it.

    Catch this to catch everything the client raises; catch a subclass for one kind of
    problem. ``code`` is the API's stable error code (a string, so a code newer than this
    client still arrives); ``"unexpected_response"`` when the answer was not the API's;
    ``"invalid_configuration"`` when the client was set up in a way it refuses (an API key in
    client mode, say), which is found before anything is sent; ``"invalid_webhook"`` when
    ``verify_webhook`` finds a delivery is not genuine; ``"wait_timeout"`` when
    ``wait_for_result`` ran out of time; None for a network problem. The message is for people
    and may change: branch on ``code`` or the class, not on it.
    """

    def __init__(
        self,
        message: str,
        *,
        code: str | None,
        status: int | None,
        details: list[ErrorDetail] | None = None,
        help_url: str | None = None,
        retry_after: int | None = None,
    ) -> None:
        super().__init__(message)
        self.message = message
        self.code = code
        #: The HTTP status, or None if no response arrived.
        self.status = status
        #: Per-field problems, on ``invalid_request``.
        self.details = details
        #: Where a person can resolve it: subscribe, pay, or sign up.
        self.help_url = help_url
        #: Seconds the API asked us to wait before trying again, if it said.
        self.retry_after = retry_after

    def __repr__(self) -> str:
        return f"{type(self).__name__}(code={self.code!r}, status={self.status!r}, message={self.message!r})"


class InvalidRequestError(DetoxifyError):
    """The request was not valid (``invalid_request``), or the text too long (``payload_too_large``)."""


class AuthenticationError(DetoxifyError):
    """The key was not accepted (``unauthorized``), or a publishable key has expired
    (``publishable_key_expired``): fetch a new one from your server."""


class PermissionDeniedError(DetoxifyError):
    """The key is genuine and may not be used this way (``key_not_allowed``): a publishable key
    from an origin or device it is not locked to, or used for anything but analyzing. Or the
    account's plan does not have what was asked for: a model (``model_not_allowed``), or an
    asynchronous call (``plan_required``). ``help_url`` says where to get it."""


class QuotaExceededError(DetoxifyError):
    """The allowance is used up: the free plan's month, the day's calls without a key, or the
    units a publishable key was given. See ``help_url``, when there is somewhere to get more."""


class AccountSuspendedError(DetoxifyError):
    """The account is suspended until its unpaid usage is paid. See ``help_url``."""


class RateLimitError(DetoxifyError):
    """Too many requests in a short time. Retried automatically first."""


class ServiceUnavailableError(DetoxifyError):
    """The service could not answer right now. Retried automatically first, except ``internal_error``."""


class NetworkError(DetoxifyError):
    """The API could not be reached, or did not answer in time. Retried automatically first."""


_CLASSES: dict[str, type[DetoxifyError]] = {
    "invalid_request": InvalidRequestError,
    "payload_too_large": InvalidRequestError,
    "unauthorized": AuthenticationError,
    "publishable_key_expired": AuthenticationError,
    "key_not_allowed": PermissionDeniedError,
    "model_not_allowed": PermissionDeniedError,
    "plan_required": PermissionDeniedError,
    "publishable_key_exhausted": QuotaExceededError,
    "quota_exceeded": QuotaExceededError,
    "anonymous_quota_exceeded": QuotaExceededError,
    "account_suspended": AccountSuspendedError,
    "rate_limited": RateLimitError,
    "internal_error": ServiceUnavailableError,
    "analysis_failed": ServiceUnavailableError,
    "overloaded": ServiceUnavailableError,
    "auth_unavailable": ServiceUnavailableError,
    "metering_unavailable": ServiceUnavailableError,
    "analysis_timeout": ServiceUnavailableError,
}


def error_class_for(code: str) -> type[DetoxifyError]:
    return _CLASSES.get(code, DetoxifyError)


def configuration_error(message: str) -> DetoxifyError:
    """A mistake in how the client was set up, found before anything is sent."""
    return DetoxifyError(message, code="invalid_configuration", status=None)

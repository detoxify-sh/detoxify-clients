package detoxify

import (
	"fmt"
	"time"
)

// ErrorDetail is one problem with one field of a request, on invalid_request.
type ErrorDetail struct {
	Path    string `json:"path"`
	Message string `json:"message"`
}

// Error is anything the API refused, or that went wrong reaching it. Every error Analyze
// returns, other than the caller's own context being done and what the caller's own key
// function or device key returned, is an *Error or one of the kinds below, and each kind
// unwraps to its *Error, so
//
//	var e *detoxify.Error
//	errors.As(err, &e)
//
// matches all of them. Match a kind (errors.As with a *QuotaExceededError, say) to handle
// one kind of problem; a code newer than this client arrives as a plain *Error.
type Error struct {
	// Code is the API's stable error code. It is a string, so a code newer than this client
	// still arrives; "unexpected_response" when the answer was not the API's;
	// "invalid_configuration" when the client was set up in a way it refuses (an API key in
	// client mode, say), which is found before anything is sent; "invalid_webhook" when
	// VerifyWebhook finds a delivery is not genuine; "wait_timeout" when WaitForResult ran out
	// of time; empty for a network problem.
	Code string
	// Status is the HTTP status, or 0 if no response arrived.
	Status int
	// Message is for people and may change: branch on Code or the kind, not on it.
	Message string
	// Details lists per-field problems, on invalid_request.
	Details []ErrorDetail
	// HelpURL is where a person can resolve it: subscribe, pay, or sign up. On quota,
	// suspension, and a model or an asynchronous call the plan does not include; empty
	// otherwise.
	HelpURL string
	// RetryAfter is how long the API asked us to wait before trying again, or 0 if it did not
	// say.
	RetryAfter time.Duration

	cause error
	// Whether the API sent Retry-After at all, so that "Retry-After: 0" retries at once
	// instead of backing off, though RetryAfter reads 0 either way.
	retryAfterGiven bool
}

func (e *Error) Error() string {
	switch {
	case e.Status == 0 && e.cause != nil:
		return fmt.Sprintf("detoxify: %s: %v", e.Message, e.cause)
	case e.Status == 0:
		return "detoxify: " + e.Message
	default:
		return fmt.Sprintf("detoxify: %s (HTTP %d): %s", e.Code, e.Status, e.Message)
	}
}

// Unwrap returns what caused a network error (a dial or timeout error from net/http), or nil.
func (e *Error) Unwrap() error { return e.cause }

// Each kind below is a type defined from Error rather than a struct embedding it. Embedding
// is impossible here: a field named Error and the method Error() cannot both be on one type.
// A defined type keeps the fields directly on the kind (q.HelpURL), and Unwrap hands back
// the same value as an *Error.

// InvalidRequestError: the request was not valid (invalid_request), or the text too long
// (payload_too_large).
type InvalidRequestError Error

// AuthenticationError: the key was not accepted (unauthorized), or a publishable key has
// expired (publishable_key_expired): fetch a new one from your server.
type AuthenticationError Error

// PermissionDeniedError: the key is genuine and may not be used this way (key_not_allowed): a
// publishable key from an origin or device it is not locked to, or used for anything but
// analyzing. Or the account's plan does not have what was asked for: a model
// (model_not_allowed), or an asynchronous call (plan_required). HelpURL says where to get it.
type PermissionDeniedError Error

// QuotaExceededError: the allowance is used up: the free plan's month (quota_exceeded), the
// day's calls without a key (anonymous_quota_exceeded), or the units a publishable key was
// given (publishable_key_exhausted). HelpURL says where to get more, when there is somewhere.
type QuotaExceededError Error

// AccountSuspendedError: the account is suspended until its unpaid usage is paid
// (account_suspended). HelpURL says where.
type AccountSuspendedError Error

// RateLimitError: too many requests in a short time (rate_limited). Retried automatically
// first.
type RateLimitError Error

// ServiceUnavailableError: the service could not answer right now. Retried automatically
// first, except internal_error.
type ServiceUnavailableError Error

// NetworkError: the API could not be reached, or did not answer in time. Retried
// automatically first. Its Code is empty and its Status 0.
type NetworkError Error

func (e *InvalidRequestError) Error() string     { return (*Error)(e).Error() }
func (e *AuthenticationError) Error() string     { return (*Error)(e).Error() }
func (e *PermissionDeniedError) Error() string   { return (*Error)(e).Error() }
func (e *QuotaExceededError) Error() string      { return (*Error)(e).Error() }
func (e *AccountSuspendedError) Error() string   { return (*Error)(e).Error() }
func (e *RateLimitError) Error() string          { return (*Error)(e).Error() }
func (e *ServiceUnavailableError) Error() string { return (*Error)(e).Error() }
func (e *NetworkError) Error() string            { return (*Error)(e).Error() }

// Unwrap returns the same error as an *Error, so errors.As with an *Error matches every kind.
func (e *InvalidRequestError) Unwrap() error     { return (*Error)(e) }
func (e *AuthenticationError) Unwrap() error     { return (*Error)(e) }
func (e *PermissionDeniedError) Unwrap() error   { return (*Error)(e) }
func (e *QuotaExceededError) Unwrap() error      { return (*Error)(e) }
func (e *AccountSuspendedError) Unwrap() error   { return (*Error)(e) }
func (e *RateLimitError) Unwrap() error          { return (*Error)(e) }
func (e *ServiceUnavailableError) Unwrap() error { return (*Error)(e) }
func (e *NetworkError) Unwrap() error            { return (*Error)(e) }

// errorFor returns e as the kind its code calls for, or as itself for a code with no kind.
func errorFor(e *Error) error {
	if e.Status == 0 {
		// No response arrived.
		return (*NetworkError)(e)
	}
	switch e.Code {
	case "invalid_request", "payload_too_large":
		return (*InvalidRequestError)(e)
	case "unauthorized", "publishable_key_expired":
		return (*AuthenticationError)(e)
	case "key_not_allowed", "model_not_allowed", "plan_required":
		return (*PermissionDeniedError)(e)
	case "quota_exceeded", "anonymous_quota_exceeded", "publishable_key_exhausted":
		return (*QuotaExceededError)(e)
	case "account_suspended":
		return (*AccountSuspendedError)(e)
	case "rate_limited":
		return (*RateLimitError)(e)
	case "internal_error", "analysis_failed", "overloaded", "auth_unavailable",
		"metering_unavailable", "analysis_timeout":
		return (*ServiceUnavailableError)(e)
	}
	return e
}

// configurationError is a mistake in how the client was set up, found before anything is
// sent. It is a plain *Error: it never goes through errorFor, which would take its missing
// status for a network problem. Its message must never hold the key it refuses.
func configurationError(message string) *Error {
	return &Error{Code: "invalid_configuration", Message: message}
}

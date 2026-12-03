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
// returns, other than the caller's own context being done, is an *Error or one of the kinds
// below, and each kind unwraps to its *Error, so
//
//	var e *detoxify.Error
//	errors.As(err, &e)
//
// matches all of them. Match a kind (errors.As with a *QuotaExceededError, say) to handle
// one kind of problem; a code newer than this client arrives as a plain *Error.
type Error struct {
	// Code is the API's stable error code. It is a string, so a code newer than this client
	// still arrives; "unexpected_response" when the answer was not the API's; empty for a
	// network problem.
	Code string
	// Status is the HTTP status, or 0 if no response arrived.
	Status int
	// Message is for people and may change: branch on Code or the kind, not on it.
	Message string
	// Details lists per-field problems, on invalid_request.
	Details []ErrorDetail
	// HelpURL is where a person can resolve it: subscribe, pay, or sign up. On quota and
	// suspension; empty otherwise.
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

// AuthenticationError: the API key was not accepted (unauthorized).
type AuthenticationError Error

// QuotaExceededError: the allowance is used up, the free plan's month (quota_exceeded) or the
// day's calls without a key (anonymous_quota_exceeded). HelpURL says where to get more.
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
func (e *QuotaExceededError) Error() string      { return (*Error)(e).Error() }
func (e *AccountSuspendedError) Error() string   { return (*Error)(e).Error() }
func (e *RateLimitError) Error() string          { return (*Error)(e).Error() }
func (e *ServiceUnavailableError) Error() string { return (*Error)(e).Error() }
func (e *NetworkError) Error() string            { return (*Error)(e).Error() }

// Unwrap returns the same error as an *Error, so errors.As with an *Error matches every kind.
func (e *InvalidRequestError) Unwrap() error     { return (*Error)(e) }
func (e *AuthenticationError) Unwrap() error     { return (*Error)(e) }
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
	case "unauthorized":
		return (*AuthenticationError)(e)
	case "quota_exceeded", "anonymous_quota_exceeded":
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

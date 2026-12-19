/** One problem with one field of a request, on `invalid_request`. */
export interface ErrorDetail {
  path: string;
  message: string;
}

interface ErrorFields {
  code: string | null;
  status: number | null;
  details?: ErrorDetail[] | null;
  helpUrl?: string | null;
  retryAfter?: number | null;
  cause?: unknown;
}

/**
 * Anything the API refused, or that went wrong reaching it. Catch this to catch everything
 * the client raises; catch a subclass for one kind of problem.
 *
 * `code` is the API's stable error code (a string, so a code newer than this client still
 * arrives); `unexpected_response` when the answer was not the API's; `invalid_configuration`
 * when the client was set up in a way it refuses (an API key in client mode, say), which is
 * found before anything is sent; `invalid_webhook` when `verifyWebhook` finds a delivery is
 * not genuine; `wait_timeout` when `waitForResult` ran out of time; null for a network
 * problem. `message` is for people and may change: branch on `code` or the class, not on it.
 */
export class DetoxifyError extends Error {
  readonly code: string | null;
  /** The HTTP status, or null if no response arrived. */
  readonly status: number | null;
  /** Per-field problems, on `invalid_request`. */
  readonly details: ErrorDetail[] | null;
  /** Where a person can resolve it: subscribe, pay, or sign up. On quota and suspension. */
  readonly helpUrl: string | null;
  /** Seconds the API asked us to wait before trying again, if it said. */
  readonly retryAfter: number | null;

  constructor(message: string, fields: ErrorFields) {
    super(message, fields.cause === undefined ? undefined : { cause: fields.cause });
    this.name = new.target.name;
    this.code = fields.code;
    this.status = fields.status;
    this.details = fields.details ?? null;
    this.helpUrl = fields.helpUrl ?? null;
    this.retryAfter = fields.retryAfter ?? null;
  }
}

/** The request was not valid (`invalid_request`), or the text too long (`payload_too_large`). */
export class InvalidRequestError extends DetoxifyError {}

/**
 * The key was not accepted (`unauthorized`), or a publishable key has expired
 * (`publishable_key_expired`): fetch a new one from your server.
 */
export class AuthenticationError extends DetoxifyError {}

/**
 * The key is genuine and may not be used this way (`key_not_allowed`): a publishable key
 * from an origin or device it is not locked to, or used for anything but analyzing. Or the
 * account's plan does not have what was asked for: a model (`model_not_allowed`), or an
 * asynchronous call (`plan_required`). `helpUrl` says where to get it.
 */
export class PermissionDeniedError extends DetoxifyError {}

/**
 * The allowance is used up: the free plan's month (`quota_exceeded`), the day's calls
 * without a key (`anonymous_quota_exceeded`), or the units a publishable key was given
 * (`publishable_key_exhausted`). `helpUrl` says where to get more, when there is somewhere.
 */
export class QuotaExceededError extends DetoxifyError {}

/** The account is suspended until its unpaid usage is paid (`account_suspended`). */
export class AccountSuspendedError extends DetoxifyError {}

/** Too many requests in a short time (`rate_limited`). Retried automatically first. */
export class RateLimitError extends DetoxifyError {}

/** The service could not answer right now. Retried automatically first, except `internal_error`. */
export class ServiceUnavailableError extends DetoxifyError {}

/** The API could not be reached, or did not answer in time. Retried automatically first. */
export class NetworkError extends DetoxifyError {}

const CLASSES: Record<string, new (message: string, fields: ErrorFields) => DetoxifyError> = {
  invalid_request: InvalidRequestError,
  payload_too_large: InvalidRequestError,
  unauthorized: AuthenticationError,
  publishable_key_expired: AuthenticationError,
  key_not_allowed: PermissionDeniedError,
  model_not_allowed: PermissionDeniedError,
  plan_required: PermissionDeniedError,
  publishable_key_exhausted: QuotaExceededError,
  quota_exceeded: QuotaExceededError,
  anonymous_quota_exceeded: QuotaExceededError,
  account_suspended: AccountSuspendedError,
  rate_limited: RateLimitError,
  internal_error: ServiceUnavailableError,
  analysis_failed: ServiceUnavailableError,
  overloaded: ServiceUnavailableError,
  auth_unavailable: ServiceUnavailableError,
  metering_unavailable: ServiceUnavailableError,
  analysis_timeout: ServiceUnavailableError,
};

/** The error for an API error code, as the right class. */
export function errorFor(message: string, fields: ErrorFields & { code: string }): DetoxifyError {
  const Class = CLASSES[fields.code] ?? DetoxifyError;

  return new Class(message, fields);
}

/** A mistake in how the client was set up, found before anything is sent. */
export function configurationError(message: string): DetoxifyError {
  return new DetoxifyError(message, { code: "invalid_configuration", status: null });
}

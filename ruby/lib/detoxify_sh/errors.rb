# frozen_string_literal: true

module DetoxifySh
  # One problem with one field of a request, on `invalid_request`.
  ErrorDetail = Data.define(:path, :message)

  # Anything the API refused, or that went wrong reaching it. Rescue this to rescue
  # everything the client raises; rescue a subclass for one kind of problem.
  #
  # `code` is the API's stable error code (a string, so a code newer than this client still
  # arrives); "unexpected_response" when the answer was not the API's; "invalid_configuration"
  # when the client was set up in a way it refuses (an API key in client mode, say), which is
  # found before anything is sent; "invalid_webhook" when `verify_webhook` finds a delivery is
  # not genuine; "wait_timeout" when `wait_for_result` ran out of time; nil for a network
  # problem. The message is for people and may change: branch on `code` or the class.
  class DetoxifyError < StandardError
    # The HTTP status, or nil if no response arrived.
    attr_reader :code, :status
    # Per-field problems (ErrorDetail), on `invalid_request`.
    attr_reader :details
    # Where a person can resolve it: subscribe, pay, or sign up.
    attr_reader :help_url
    # Seconds the API asked us to wait before trying again, if it said.
    attr_reader :retry_after

    def initialize(message, code:, status:, details: nil, help_url: nil, retry_after: nil)
      super(message)
      @code = code
      @status = status
      @details = details
      @help_url = help_url
      @retry_after = retry_after
    end
  end

  # The usual name for a gem's base error.
  Error = DetoxifyError

  # The request was not valid (`invalid_request`), or the text too long (`payload_too_large`).
  class InvalidRequestError < DetoxifyError; end

  # The key was not accepted (`unauthorized`), or a publishable key has expired
  # (`publishable_key_expired`): fetch a new one from your server.
  class AuthenticationError < DetoxifyError; end

  # The key is genuine and may not be used this way (`key_not_allowed`): a publishable key
  # from an origin or device it is not locked to, or used for anything but analyzing. Or the
  # account's plan does not have what was asked for: a model (`model_not_allowed`), or an
  # asynchronous call (`plan_required`). `help_url` says where to get it.
  class PermissionDeniedError < DetoxifyError; end

  # The allowance is used up: the free plan's month, the day's calls without a key, or the
  # units a publishable key was given (`publishable_key_exhausted`).
  class QuotaExceededError < DetoxifyError; end

  # The account is suspended until its unpaid usage is paid.
  class AccountSuspendedError < DetoxifyError; end

  # Too many requests in a short time. Retried automatically first.
  class RateLimitError < DetoxifyError; end

  # The service could not answer right now. Retried automatically first, except `internal_error`.
  class ServiceUnavailableError < DetoxifyError; end

  # The API could not be reached, or did not answer in time. Retried automatically first.
  class NetworkError < DetoxifyError; end

  ERROR_CLASSES = {
    "invalid_request" => InvalidRequestError,
    "payload_too_large" => InvalidRequestError,
    "unauthorized" => AuthenticationError,
    "publishable_key_expired" => AuthenticationError,
    "key_not_allowed" => PermissionDeniedError,
    "model_not_allowed" => PermissionDeniedError,
    "plan_required" => PermissionDeniedError,
    "publishable_key_exhausted" => QuotaExceededError,
    "quota_exceeded" => QuotaExceededError,
    "anonymous_quota_exceeded" => QuotaExceededError,
    "account_suspended" => AccountSuspendedError,
    "rate_limited" => RateLimitError,
    "internal_error" => ServiceUnavailableError,
    "analysis_failed" => ServiceUnavailableError,
    "overloaded" => ServiceUnavailableError,
    "auth_unavailable" => ServiceUnavailableError,
    "metering_unavailable" => ServiceUnavailableError,
    "analysis_timeout" => ServiceUnavailableError
  }.freeze
  private_constant :ERROR_CLASSES

  def self.error_class_for(code)
    ERROR_CLASSES.fetch(code, DetoxifyError)
  end

  # A mistake in how the client was set up, found before anything is sent.
  def self.configuration_error(message)
    DetoxifyError.new(message, code: "invalid_configuration", status: nil)
  end
end

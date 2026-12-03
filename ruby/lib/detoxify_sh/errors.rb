# frozen_string_literal: true

module DetoxifySh
  # One problem with one field of a request, on `invalid_request`.
  ErrorDetail = Data.define(:path, :message)

  # Anything the API refused, or that went wrong reaching it. Rescue this to rescue
  # everything the client raises; rescue a subclass for one kind of problem.
  #
  # `code` is the API's stable error code (a string, so a code newer than this client still
  # arrives); "unexpected_response" when the answer was not the API's; nil for a network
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

  # The API key was not accepted (`unauthorized`).
  class AuthenticationError < DetoxifyError; end

  # The allowance is used up: the free plan's month, or the day's calls without a key.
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
end

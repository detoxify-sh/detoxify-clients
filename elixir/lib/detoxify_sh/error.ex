defmodule DetoxifySh.Error do
  @moduledoc """
  An error from the API that no more specific exception describes, including codes newer than
  this client. Every exception the client returns has the same fields:

    * `:code` - the API's stable error code, a string (so a code newer than this client still
      arrives); `"unexpected_response"` when the answer was not the API's;
      `"invalid_configuration"` when the client was set up in a way it refuses (an API key in
      client mode, say), which is found before anything is sent; `"invalid_webhook"` when
      `DetoxifySh.Webhooks.verify/4` finds a delivery is not genuine; `"wait_timeout"` when
      `DetoxifySh.wait_for_result/3` gave up on a result still pending; `nil` for a network
      problem.
    * `:status` - the HTTP status, or `nil` if no response arrived.
    * `:message` - for people, and it may change: match on the module or `:code`, not on it.
    * `:details` - per-field problems on `invalid_request`, as a list of
      `%{path: String.t(), message: String.t()}`; otherwise `nil`.
    * `:help_url` - where a person can resolve it (subscribe, pay or sign up), on quota and
      suspension.
    * `:retry_after` - seconds the API asked us to wait before trying again, if it said.

  The exceptions are `DetoxifySh.InvalidRequestError`, `DetoxifySh.AuthenticationError`,
  `DetoxifySh.PermissionDeniedError`, `DetoxifySh.QuotaExceededError`,
  `DetoxifySh.AccountSuspendedError`, `DetoxifySh.RateLimitError`,
  `DetoxifySh.ServiceUnavailableError`, `DetoxifySh.NetworkError` and this one. None holds a
  key, so none can print it.
  """
  defexception [:code, :status, :message, :details, :help_url, :retry_after]

  @type detail :: %{path: String.t(), message: String.t()}

  @type t :: %{
          __struct__: module(),
          __exception__: true,
          code: String.t() | nil,
          status: pos_integer() | nil,
          message: String.t(),
          details: [detail()] | nil,
          help_url: String.t() | nil,
          retry_after: non_neg_integer() | nil
        }

  # Each kind is its own exception rather than one exception with a `kind` field, so a caller
  # can match `{:error, %DetoxifySh.QuotaExceededError{help_url: url}}` directly.
  @modules %{
    "invalid_request" => DetoxifySh.InvalidRequestError,
    "payload_too_large" => DetoxifySh.InvalidRequestError,
    "unauthorized" => DetoxifySh.AuthenticationError,
    "publishable_key_expired" => DetoxifySh.AuthenticationError,
    "key_not_allowed" => DetoxifySh.PermissionDeniedError,
    "model_not_allowed" => DetoxifySh.PermissionDeniedError,
    "plan_required" => DetoxifySh.PermissionDeniedError,
    "publishable_key_exhausted" => DetoxifySh.QuotaExceededError,
    "quota_exceeded" => DetoxifySh.QuotaExceededError,
    "anonymous_quota_exceeded" => DetoxifySh.QuotaExceededError,
    "account_suspended" => DetoxifySh.AccountSuspendedError,
    "rate_limited" => DetoxifySh.RateLimitError,
    "internal_error" => DetoxifySh.ServiceUnavailableError,
    "analysis_failed" => DetoxifySh.ServiceUnavailableError,
    "overloaded" => DetoxifySh.ServiceUnavailableError,
    "auth_unavailable" => DetoxifySh.ServiceUnavailableError,
    "metering_unavailable" => DetoxifySh.ServiceUnavailableError,
    "analysis_timeout" => DetoxifySh.ServiceUnavailableError
  }

  @doc false
  # The exception for an API error code, as the right module.
  @spec for_code(String.t(), keyword()) :: t()
  def for_code(code, fields) do
    Map.get(@modules, code, __MODULE__) |> struct!([{:code, code} | fields])
  end

  @doc false
  # A mistake in how the client was set up, found before anything is sent. The message never
  # names the key that was refused.
  @spec configuration(String.t()) :: t()
  def configuration(message), do: local("invalid_configuration", message)

  @doc false
  # An error the client itself found, with no response behind it: a setup it refuses, a
  # webhook delivery that is not genuine (`invalid_webhook`), a result still pending when the
  # wait for it ran out (`wait_timeout`).
  @spec local(String.t(), String.t()) :: t()
  def local(code, message) do
    %__MODULE__{
      message: message,
      code: code,
      status: nil,
      details: nil,
      help_url: nil,
      retry_after: nil
    }
  end
end

defmodule DetoxifySh.InvalidRequestError do
  @moduledoc "The request was not valid (`invalid_request`), or the text too long (`payload_too_large`)."
  defexception [:code, :status, :message, :details, :help_url, :retry_after]
end

defmodule DetoxifySh.AuthenticationError do
  @moduledoc """
  The key was not accepted (`unauthorized`), or a publishable key has expired
  (`publishable_key_expired`): fetch a new one from your server.
  """
  defexception [:code, :status, :message, :details, :help_url, :retry_after]
end

defmodule DetoxifySh.PermissionDeniedError do
  @moduledoc """
  The key is genuine and may not be used this way (`key_not_allowed`): a publishable key from
  an origin or device it is not locked to, or used for anything but analyzing. Or the account
  may not use the model it named (`model_not_allowed`) or make asynchronous calls
  (`plan_required`): `:help_url` says where to get a plan that may.
  """
  defexception [:code, :status, :message, :details, :help_url, :retry_after]
end

defmodule DetoxifySh.QuotaExceededError do
  @moduledoc """
  The allowance is used up: the free plan's month (`quota_exceeded`), the day's calls without a
  key (`anonymous_quota_exceeded`), or the units a publishable key was given
  (`publishable_key_exhausted`). `:help_url` says where to get more, when there is somewhere.
  """
  defexception [:code, :status, :message, :details, :help_url, :retry_after]
end

defmodule DetoxifySh.AccountSuspendedError do
  @moduledoc "The account is suspended until its unpaid usage is paid (`account_suspended`)."
  defexception [:code, :status, :message, :details, :help_url, :retry_after]
end

defmodule DetoxifySh.RateLimitError do
  @moduledoc "Too many requests in a short time (`rate_limited`). Retried automatically first."
  defexception [:code, :status, :message, :details, :help_url, :retry_after]
end

defmodule DetoxifySh.ServiceUnavailableError do
  @moduledoc """
  The service could not answer right now. Retried automatically first, except `internal_error`.
  """
  defexception [:code, :status, :message, :details, :help_url, :retry_after]
end

defmodule DetoxifySh.NetworkError do
  @moduledoc """
  The API could not be reached, or did not answer in time. Retried automatically first. Its
  `:code` and `:status` are `nil`.
  """
  defexception [:code, :status, :message, :details, :help_url, :retry_after]
end

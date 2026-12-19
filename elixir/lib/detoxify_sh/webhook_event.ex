defmodule DetoxifySh.WebhookEvent do
  @moduledoc """
  What a webhook's delivery says happened, as `DetoxifySh.Webhooks.verify/4` returns it: a
  result is ready, or the call could not be scored.

    * `:id` - this delivery's id, the same on every retry: drop one you have already handled.
    * `:type` - `"analysis.completed"` or `"analysis.failed"`; or a type newer than this
      client, as sent.
    * `:created` - when the result was ready, ISO 8601.
    * `:environment` - the environment the call named.
    * `:result_id` - the id the call was answered with (the `:id` of its
      `DetoxifySh.Submission`).
    * `:result` - the scores, on `"analysis.completed"`: what `DetoxifySh.analyze/3` would
      have returned. Otherwise `nil`.
    * `:error` - why, on `"analysis.failed"`: `%{code: code, message: message}`. Otherwise
      `nil`.
  """
  @enforce_keys [:id, :type, :created, :environment, :result_id]
  defstruct [:id, :type, :created, :environment, :result_id, :result, :error]

  @type t :: %__MODULE__{
          id: String.t(),
          type: String.t(),
          created: String.t(),
          environment: String.t(),
          result_id: String.t(),
          result: DetoxifySh.Result.t() | nil,
          error: %{code: String.t(), message: String.t()} | nil
        }
end

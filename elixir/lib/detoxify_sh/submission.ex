defmodule DetoxifySh.Submission do
  @moduledoc """
  What `DetoxifySh.submit/4` returns, and `DetoxifySh.submit_large/4` for each segment: where
  the result will be.

    * `:id` - the result's id: what `DetoxifySh.get_result/2` takes, and what a webhook's
      delivery names.
    * `:status` - as the API sent it, always `"pending"`: the text has been taken, not scored.
    * `:environment` - the environment the call named.
  """
  @enforce_keys [:id, :status, :environment]
  defstruct @enforce_keys

  @type t :: %__MODULE__{id: String.t(), status: String.t(), environment: String.t()}
end

defmodule DetoxifySh.AsyncResult do
  @moduledoc """
  The result of an asynchronous call, as `DetoxifySh.get_result/2` finds it: not scored yet,
  scored, or failed. Tell them apart by `:status`:

    * `:pending` - not scored yet. `:result` and `:error` are `nil`.
    * `:completed` - `:result` is what `DetoxifySh.analyze/3` would have returned, a
      `%DetoxifySh.Result{}`.
    * `:failed` - `:error` says why it could not be scored: `%{code: code, message: message}`,
      the code one of the API's error codes.
  """
  @enforce_keys [:id, :status]
  defstruct [:id, :status, :result, :error]

  @type t :: %__MODULE__{
          id: String.t(),
          status: :pending | :completed | :failed,
          result: DetoxifySh.Result.t() | nil,
          error: %{code: String.t(), message: String.t()} | nil
        }
end

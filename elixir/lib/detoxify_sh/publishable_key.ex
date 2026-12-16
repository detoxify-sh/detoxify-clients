defmodule DetoxifySh.PublishableKey do
  @moduledoc """
  A publishable key, as `DetoxifySh.create_publishable_key/2` returns it:

    * `:id` - the key's id, which its usage is listed under. Not a credential.
    * `:key` - the key itself (`dtxp_…`): what you send to the browser or device.
    * `:expires_at` - when it stops working, ISO 8601, as the API wrote it.
    * `:allowed_origins`, `:device_key`, `:max_units`, `:label` - what the key was locked to,
      each `nil` where it was not.

  Its inspected form leaves out `:key`, so logging one cannot leak it.
  """
  @derive {Inspect, except: [:key]}
  @enforce_keys [:id, :key, :expires_at, :allowed_origins, :device_key, :max_units, :label]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          id: String.t(),
          key: String.t(),
          expires_at: String.t(),
          allowed_origins: [String.t()] | nil,
          device_key: String.t() | nil,
          max_units: integer() | nil,
          label: String.t() | nil
        }
end

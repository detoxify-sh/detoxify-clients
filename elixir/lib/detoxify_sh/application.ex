defmodule DetoxifySh.Application do
  @moduledoc false
  use Application

  # Starts the default cache, so a client caches with no setup: a library that asked every
  # caller to add a child to their supervisor would leave the cache off for anyone who did not
  # read that far, and the API charges for repeated texts. `config :detoxify_sh, cache: false`
  # leaves it out.
  @impl true
  def start(_type, _args) do
    cache =
      case Application.get_env(:detoxify_sh, :cache, []) do
        false -> []
        # A store (see DetoxifySh.Cache.Store): clients keep results there, not in memory.
        {_module, _options} -> []
        options -> [{DetoxifySh.Cache, Keyword.put(options, :name, DetoxifySh.Cache)}]
      end

    # Always started, whatever the cache's setting: a client is plain data, so a publishable
    # key its function fetched has nowhere else to be kept between calls.
    children = cache ++ [{DetoxifySh.KeyStore, name: DetoxifySh.KeyStore}]

    Supervisor.start_link(children, strategy: :one_for_one, name: DetoxifySh.Supervisor)
  end
end

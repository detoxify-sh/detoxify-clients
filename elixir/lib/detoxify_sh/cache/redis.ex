defmodule DetoxifySh.Cache.Redis do
  @moduledoc """
  Keeps results in Redis, or anything that speaks its protocol (Valkey, KeyDB, Dragonfly),
  through a [Redix](https://hexdocs.pm/redix) connection you have already started:

      children = [{Redix, name: :redix}]

      DetoxifySh.new(cache: {DetoxifySh.Cache.Redis, conn: :redix})

  This package does not depend on Redix; it calls yours.

  Options:

    * `:conn` - required: the connection's name or pid.
    * `:ttl_seconds` - how long a result is kept, in place of the client's six hours.
    * `:module` - the module whose `command(conn, command)` is called. Default `Redix`.
      Anything with the same function and answers will do, such as a wrapper around a pool
      or a cluster client.
  """
  @behaviour DetoxifySh.Cache.Store

  @impl true
  def init(options) do
    options = Keyword.validate!(options, [:conn, :ttl_seconds, module: Redix])
    ttl = options[:ttl_seconds]

    if is_nil(options[:conn]) do
      raise ArgumentError, "DetoxifySh.Cache.Redis needs :conn, a Redix connection's name or pid"
    end

    unless is_atom(options[:module]) do
      raise ArgumentError, ":module must be a module with command/2, such as Redix"
    end

    unless is_nil(ttl) or (is_integer(ttl) and ttl >= 1) do
      raise ArgumentError, ":ttl_seconds must be a whole number of seconds, 1 or more"
    end

    %{conn: options[:conn], module: options[:module], ttl_seconds: ttl}
  end

  @impl true
  def get(key, %{conn: conn, module: module}) do
    # Called through a variable, so that Redix need not be there to compile this.
    case module.command(conn, ["GET", key]) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      {:ok, nil} -> :miss
      {:ok, other} -> {:error, {:unexpected_answer, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def set(key, value, ttl_seconds, %{conn: conn, module: module, ttl_seconds: fixed}) do
    case module.command(conn, ["SET", key, value, "EX", Integer.to_string(fixed || ttl_seconds)]) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end

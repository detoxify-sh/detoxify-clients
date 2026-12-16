# frozen_string_literal: true

module DetoxifySh
  # Keeps results in Redis, or anything that speaks its protocol (Valkey, KeyDB, Dragonfly),
  # through a client you have already connected:
  #
  #   DetoxifySh::Client.new(cache: DetoxifySh::RedisStore.new(Redis.new))
  #
  # It takes a `redis` gem client (`get`, and `set` with `ex:`), a `redis-client` one
  # (`call`), or a pool of either: anything with `with`, such as a ConnectionPool. This gem
  # does not depend on a Redis client; it calls yours.
  class RedisStore
    # ttl_seconds: how long a result is kept, in place of the client's six hours.
    def initialize(redis, ttl_seconds: nil)
      unless redis.respond_to?(:with) || command_style(redis)
        raise ArgumentError, "RedisStore needs a Redis client with get and set, or with call, or a pool of one."
      end

      @redis = redis
      @ttl_seconds = Store.checked_ttl(ttl_seconds)
      # One connection is used by one thread at a time; a pool hands each its own.
      @lock = Mutex.new
    end

    def get(key)
      checkout { |redis| command_style(redis) == :call ? redis.call("GET", key) : redis.get(key) }
    end

    def set(key, value, ttl_seconds)
      seconds = @ttl_seconds || ttl_seconds
      checkout do |redis|
        if command_style(redis) == :call
          redis.call("SET", key, value, "EX", seconds)
        else
          redis.set(key, value, ex: seconds)
        end
      end
      nil
    end

    private

    def checkout(&)
      @redis.respond_to?(:with) ? @redis.with(&) : @lock.synchronize { yield @redis }
    end

    # How this client takes a command: by method, as the `redis` gem does, or through `call`.
    def command_style(redis)
      if redis.respond_to?(:get) && redis.respond_to?(:set) then :methods
      elsif redis.respond_to?(:call) then :call
      end
    end
  end
end

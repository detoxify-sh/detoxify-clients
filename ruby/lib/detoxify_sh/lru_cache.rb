# frozen_string_literal: true

module DetoxifySh
  # A least-recently-used cache with an optional time to live, kept in a Hash, whose order is
  # insertion order: re-inserting a key on every read makes the first key the least recently
  # used.
  #
  # Reading an entry makes it recently used but does not extend its life: its age is measured
  # from when it was stored, so a result read constantly is still refetched after max_age (and
  # a change of model on the server is picked up). Safe to share between threads.
  class LRUCache
    # How many results a client keeps by default.
    DEFAULT_MAX_SIZE = 1000
    # How long, in seconds, a client keeps a result by default: six hours.
    DEFAULT_MAX_AGE = 6 * 60 * 60

    MONOTONIC = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    private_constant :MONOTONIC

    attr_reader :max_size, :max_age

    # max_size: how many entries to keep; 0 keeps none. max_age: seconds from when an entry was
    # stored, or nil to keep it until it is pushed out. clock: a monotonic clock in seconds, for
    # tests.
    def initialize(max_size: DEFAULT_MAX_SIZE, max_age: DEFAULT_MAX_AGE, clock: MONOTONIC)
      unless max_size.is_a?(Integer) && max_size >= 0
        raise ArgumentError, "cache max_size must be a whole number, 0 or more."
      end
      unless max_age.nil? || (max_age.is_a?(Numeric) && max_age.positive?)
        raise ArgumentError, "cache max_age must be more than 0, or nil."
      end

      @max_size = max_size
      @max_age = max_age
      @clock = clock
      @entries = {}
      @lock = Mutex.new
    end

    def size
      @lock.synchronize { @entries.size }
    end

    def get(key)
      @lock.synchronize do
        entry = @entries.delete(key)
        return nil if entry.nil?
        return nil if @max_age && @clock.call - entry[1] >= @max_age

        @entries[key] = entry
        entry[0]
      end
    end

    def set(key, value)
      return if @max_size.zero?

      @lock.synchronize do
        @entries.delete(key)
        @entries.delete(@entries.each_key.first) if @entries.size >= @max_size
        @entries[key] = [value, @clock.call].freeze
      end
    end

    def clear
      @lock.synchronize { @entries.clear }
    end
  end
end

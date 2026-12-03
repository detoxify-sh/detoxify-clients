# frozen_string_literal: true

require_relative "test_helper"

class TestLRUCache < Minitest::Test
  # A clock the test moves by hand.
  class Clock
    attr_accessor :now

    def initialize
      @now = 0
    end

    def to_proc
      -> { @now }
    end
  end

  def test_returns_what_was_stored_and_nothing_for_a_key_it_does_not_hold
    cache = DetoxifySh::LRUCache.new
    cache.set("a", 1)
    assert_equal 1, cache.get("a")
    assert_nil cache.get("b")
  end

  def test_defaults_to_1000_entries_kept_six_hours
    cache = DetoxifySh::LRUCache.new
    assert_equal 1000, cache.max_size
    assert_equal 6 * 60 * 60, cache.max_age
  end

  def test_evicts_the_least_recently_used_where_reading_an_entry_uses_it
    cache = DetoxifySh::LRUCache.new(max_size: 2)
    cache.set("a", 1)
    cache.set("b", 2)
    cache.get("a")
    cache.set("c", 3)
    assert_nil cache.get("b")
    assert_equal 1, cache.get("a")
    assert_equal 3, cache.get("c")
    assert_equal 2, cache.size
  end

  def test_expires_an_entry_max_age_after_it_was_stored_however_often_it_is_read
    clock = Clock.new
    cache = DetoxifySh::LRUCache.new(max_age: 100, clock: clock.to_proc)
    cache.set("a", 1)
    clock.now = 60
    assert_equal 1, cache.get("a")
    clock.now = 99
    assert_equal 1, cache.get("a")
    clock.now = 100
    assert_nil cache.get("a")
    assert_equal 0, cache.size
  end

  def test_keeps_entries_indefinitely_with_max_age_nil
    clock = Clock.new
    cache = DetoxifySh::LRUCache.new(max_age: nil, clock: clock.to_proc)
    cache.set("a", 1)
    clock.now = 365 * 24 * 60 * 60
    assert_equal 1, cache.get("a")
  end

  def test_replaces_an_entry_stored_again_and_restarts_its_age
    clock = Clock.new
    cache = DetoxifySh::LRUCache.new(max_size: 2, max_age: 100, clock: clock.to_proc)
    cache.set("a", 1)
    cache.set("b", 2)
    clock.now = 90
    cache.set("a", 10)
    assert_equal 2, cache.size
    clock.now = 180
    assert_equal 10, cache.get("a")
    assert_nil cache.get("b")
  end

  def test_keeps_nothing_with_max_size_0
    cache = DetoxifySh::LRUCache.new(max_size: 0)
    cache.set("a", 1)
    assert_nil cache.get("a")
  end

  def test_clears
    cache = DetoxifySh::LRUCache.new
    cache.set("a", 1)
    cache.clear
    assert_nil cache.get("a")
  end

  def test_refuses_a_size_or_an_age_that_makes_no_sense
    [{ max_size: -1 }, { max_size: 1.5 }, { max_size: nil }, { max_age: 0 }, { max_age: -5 },
     { max_age: "1" }].each do |options|
      assert_raises(ArgumentError, options.inspect) { DetoxifySh::LRUCache.new(**options) }
    end
  end

  def test_is_safe_to_share_between_threads
    cache = DetoxifySh::LRUCache.new(max_size: 50)
    8.times.map do |offset|
      Thread.new do
        2000.times do |i|
          cache.set((offset + i) % 200, i)
          cache.get(((offset * 7) + i) % 200)
        end
      end
    end.each(&:join)
    assert_equal 50, cache.size
  end
end

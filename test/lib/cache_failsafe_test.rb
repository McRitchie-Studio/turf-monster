require "test_helper"

# [unit] CacheFailsafe: inside `during`, a cache store that raises is a cold
# cache. Outside it, a store that raises still raises.
class CacheFailsafeTest < ActiveSupport::TestCase
  # A store whose reads work and whose writes fail, for the fetch that has
  # computed its value and cannot store it.
  class ReadOnlyStore < ActiveSupport::Cache::MemoryStore
    private

    def write_entry(*, **)
      raise DeadCacheStore::Down, "the cache store is down (write)"
    end
  end

  # A store class that defines the public operations itself, so the guard
  # prepended over ActiveSupport::Cache::Store sits BEHIND them.
  class LoudStore < ActiveSupport::Cache::Store
    %i[read write delete exist? fetch].each do |name|
      define_method(name) { |*, **, &_block| raise DeadCacheStore::Down, "the cache store is down (#{name})" }
    end
  end

  setup { @dead = DeadCacheStore.new }

  test "a store whose class defines read and fetch itself is guarded too, once it is Rails.cache" do
    loud = LoudStore.new
    Rails.stub :cache, loud do
      assert_raises(DeadCacheStore::Down) { Rails.cache.read("k") }
      CacheFailsafe.during do
        assert_nil Rails.cache.read("k")
        assert_equal false, Rails.cache.write("k", 1)
        assert_equal false, Rails.cache.delete("k")
        assert_equal false, Rails.cache.exist?("k")
        assert_equal 7, Rails.cache.fetch("k") { 7 }
      end
      # Guarded once, and inert again outside the block.
      assert_raises(DeadCacheStore::Down) { Rails.cache.read("k") }
      CacheFailsafe.during { assert_nil Rails.cache.read("k") }
      assert_equal 1, loud.singleton_class.ancestors.count(CacheFailsafe::Front)
    end
  end

  test "CONTROL: outside the failsafe a dead store raises on every operation" do
    assert_raises(DeadCacheStore::Down) { @dead.read("k") }
    assert_raises(DeadCacheStore::Down) { @dead.write("k", 1) }
    assert_raises(DeadCacheStore::Down) { @dead.delete("k") }
    assert_raises(DeadCacheStore::Down) { @dead.exist?("k") }
    assert_raises(DeadCacheStore::Down) { @dead.fetch("k") { 1 } }
    assert_not CacheFailsafe.active?
  end

  test "inside the failsafe a read is a miss, and a write and a delete answer false" do
    CacheFailsafe.during do
      assert_nil @dead.read("k")
      assert_equal false, @dead.exist?("k")
      assert_equal false, @dead.write("k", 1)
      assert_equal false, @dead.delete("k")
      assert_nil @dead.fetch("k")
    end
    assert_equal 5, @dead.calls, "CONTROL: each operation reached the dead store"
  end

  test "inside the failsafe a fetch runs its block once and answers its value" do
    runs = 0
    value = CacheFailsafe.during { @dead.fetch("k", expires_in: 1.minute) { runs += 1; :computed } }

    assert_equal :computed, value
    assert_equal 1, runs
  end

  test "a fetch whose write fails answers the value its block computed, without running it again" do
    runs = 0
    value = CacheFailsafe.during { ReadOnlyStore.new.fetch("k") { runs += 1; :computed } }

    assert_equal :computed, value
    assert_equal 1, runs
  end

  test "the block's own error is raised as it is, and the block is not run again" do
    runs = 0
    error = assert_raises(ArgumentError) do
      CacheFailsafe.during { @dead.fetch("k") { runs += 1; raise ArgumentError, "the block's own" } }
    end

    assert_equal "the block's own", error.message
    assert_equal 1, runs
  end

  test "a working store is untouched inside the failsafe" do
    store = ActiveSupport::Cache::MemoryStore.new
    CacheFailsafe.during do
      assert store.write("k", 1)
      assert_equal 1, store.read("k")
      assert_equal 1, store.fetch("k") { 2 }
      assert store.delete("k")
      assert_equal 2, store.fetch("k") { 2 }
    end
  end

  test "the failsafe ends with its block, on a raise too, and nests" do
    assert_raises(RuntimeError) { CacheFailsafe.during { raise "boom" } }
    assert_not CacheFailsafe.active?

    CacheFailsafe.during do
      CacheFailsafe.during { assert CacheFailsafe.active? }
      assert CacheFailsafe.active?
    end
    assert_not CacheFailsafe.active?
  end

  test "it is scoped to its thread" do
    seen = nil
    CacheFailsafe.during { Thread.new { seen = CacheFailsafe.active? }.join }

    assert_equal false, seen
  end
end

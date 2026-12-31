# A cache store that is down: every operation raises, as a store does whose
# server is unreachable and whose client does not swallow the error.
# Production's Redis store swallows its own connection errors, so no
# production page has met this; the operator's brake pages are held to
# working without the cache (lib/cache_failsafe.rb).
#
# A real ActiveSupport::Cache::Store, failing where a store fails: at the
# entry it reads, writes or deletes.
#
#   Rails.stub :cache, DeadCacheStore.new do ... end
class DeadCacheStore < ActiveSupport::Cache::Store
  class Down < StandardError; end

  # How many operations reached the dead server.
  attr_reader :calls

  def initialize(*)
    super
    @calls = 0
  end

  def increment(*, **) = down!(:increment)
  def decrement(*, **) = down!(:decrement)
  def delete_matched(*, **) = down!(:delete_matched)
  def clear(*, **) = down!(:clear)

  private

  def read_entry(*, **) = down!(:read)
  def write_entry(*, **) = down!(:write)
  def delete_entry(*, **) = down!(:delete)

  def down!(operation)
    @calls += 1
    raise Down, "the cache store is down (#{operation})"
  end
end

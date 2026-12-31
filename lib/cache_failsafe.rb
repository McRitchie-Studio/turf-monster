# A request that must work when the cache store is down.
#
# Inside `CacheFailsafe.during`, a cache operation that raises is a cold
# cache and not an error: a read answers nil, a fetch runs its block, a write
# or a delete answers false. The failure is logged by class and never raised.
# Outside it, nothing changes.
#
# WHO USES IT. The operator's emergency pause: /admin/vault_state and
# /admin/vault_init run every action inside it (Admin::OperatorRelayActions).
# Those pages render the app layout, which reads the cache for the navbar and
# for the theme (the engine's own helper), and their confirm step deletes a
# cache key. Each of those raised when the store raised, so the page answered
# 500 and a confirmed pause answered 422.
#
# Production's Redis store swallows its own connection errors (its
# error_handler, config/environments/production.rb), so this was latent. The
# brake does not rely on that: a store that raises anything, for any reason,
# does not stop it.
#
# ONE PLACE, AND WHY IT IS THE STORE. The reads are in this app, in the
# engine gem and in the layout. A guard at each call site covers the ones
# written today. This covers every call a guarded request makes, through the
# four public operations every store inherits from ActiveSupport::Cache::Store.
#
# NOT COVERED: `increment` and `decrement` (each store defines its own; the
# relay's counter, Solana::RelayThrottle, fails open by itself) and the
# Rack::Attack throttles, which run before any controller.
#
# DO NOT WIDEN IT to a request where a cache miss is not safe. A lease or a
# counter that decides whether money moves must see its store fail.
module CacheFailsafe
  KEY = :cache_failsafe

  GUARD_LOCK = Mutex.new

  def self.during
    previous = Thread.current[KEY]
    Thread.current[KEY] = true
    guard!(Rails.cache)
    yield
  ensure
    Thread.current[KEY] = previous
  end

  def self.active?
    Thread.current[KEY] == true
  end

  # Put the guard IN FRONT of this store object's own methods. The prepend
  # over ActiveSupport::Cache::Store (config/initializers/cache_failsafe.rb)
  # sits behind a store class that defines `read` or `fetch` itself, and such
  # a store would raise straight past it. A module prepended to the object's
  # singleton class is first in line whatever its class defines. Once per
  # store object; inert outside `during`, like the other.
  def self.guard!(store)
    return if store.nil? || store.singleton_class.include?(Front)

    GUARD_LOCK.synchronize do
      store.singleton_class.prepend(Front) unless store.singleton_class.include?(Front)
    end
  rescue StandardError => e
    Rails.logger.warn("[cache] could not guard #{store.class}: #{e.class}")
  end

  def self.unavailable(operation, error)
    Rails.logger.warn("[cache] #{operation} unavailable, answered as a miss: #{error.class}")
  end

  # Prepended over ActiveSupport::Cache::Store
  # (config/initializers/cache_failsafe.rb).
  module Store
    def read(name, options = nil)
      return super unless CacheFailsafe.active?

      begin
        super
      rescue StandardError => e
        CacheFailsafe.unavailable(:read, e)
        nil
      end
    end

    def exist?(name, options = nil)
      return super unless CacheFailsafe.active?

      begin
        super
      rescue StandardError => e
        CacheFailsafe.unavailable(:exist?, e)
        false
      end
    end

    def write(name, value, options = nil)
      return super unless CacheFailsafe.active?

      begin
        super
      rescue StandardError => e
        CacheFailsafe.unavailable(:write, e)
        false
      end
    end

    def delete(name, options = nil)
      return super unless CacheFailsafe.active?

      begin
        super
      rescue StandardError => e
        CacheFailsafe.unavailable(:delete, e)
        false
      end
    end

    # The block's own error is the caller's and is raised as it is. Only the
    # STORE's failure is answered: before the block ran, by running it; after
    # it ran (the write failed), with the value it returned. The block never
    # runs twice.
    def fetch(name, options = nil, &block)
      return super unless CacheFailsafe.active?

      stage = :store
      value = nil
      tracked = block && lambda do |*args|
        stage = :block
        value = block.call(*args)
        stage = :computed
        value
      end

      begin
        super(name, options, &tracked)
      rescue StandardError => e
        raise if stage == :block

        CacheFailsafe.unavailable(:fetch, e)
        return value if stage == :computed

        block&.call(name)
      end
    end
  end

  # The same guard as its own module, for CacheFailsafe.guard!: a store object
  # already has Store among its ancestors, so only a second module can be put
  # in front of its class.
  Front = Store.dup
end

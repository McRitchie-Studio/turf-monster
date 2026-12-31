module Solana
  # A per-key counter for the relay endpoints, beside the per-user Rack::Attack
  # throttles (config/initializers/rack_attack.rb).
  #
  # Rack::Attack keys on the session's user id, read from the cookie before any
  # controller runs. It cannot key on the WALLET, which only the controller
  # knows. These endpoints front a paid RPC provider and a broadcast, so the
  # address is counted too: several accounts that share one wallet share one
  # allowance.
  #
  # Fails open. A cache outage must not stop a rename or a cash-out; the
  # per-user throttle and each flow's own state machine still stand.
  module RelayThrottle
    def self.over?(bucket, key, limit:, period: 60, cache: Rails.cache)
      return false if key.blank?

      window = Time.current.to_i / period
      count = cache.increment("relay_throttle/#{bucket}/#{key}/#{window}", 1, expires_in: period * 2)
      count.is_a?(Integer) && count > limit
    rescue StandardError => e
      Rails.logger.warn("[relay][throttle] #{bucket} counter unavailable: #{e.class}")
      false
    end
  end
end

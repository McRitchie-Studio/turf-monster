module Solana
  # Reads what /proof-of-reserves shows: each listed contest's Contest account
  # and its prize-pool token account, on the SERVER, through the app's own RPC
  # provider (Solana::Config.client).
  #
  # WHY THE SERVER. The page used to read from the visitor's browser, one call
  # per account, against the cluster's public endpoint. That endpoint answers
  # 403 to any request carrying an Origin header, so every visitor saw no
  # balance at all. The keyed provider cannot go to a browser, so the server
  # reads and the page renders the answer. Read-only: no key, no signature, no
  # transaction.
  #
  # ONE CALL. Every account rides one `getMultipleAccounts` (BATCH accounts a
  # call, the RPC's own limit), and the answer is cached FRESH_FOR, so the
  # provider sees about one call per cache window however many people load the
  # page. A failed read is held FAILURE_HOLD, so an outage is not hammered.
  #
  # THE RULE THIS CLASS EXISTS FOR: a wrong number is worse than no number.
  # A read that failed is never a zero. Each row says which of these it is:
  #
  #   :ok          both accounts read and checked
  #   :missing     the cluster answered that the Contest account is not there
  #   :unreadable  no trustworthy answer (RPC error, wrong owner, wrong shape,
  #                or a Contest account that is not this contest's)
  #
  # A read with NO :ok row is :unavailable, whatever the other rows say. When
  # every listed Contest account reads null, the likeliest cause is that the
  # read went to the wrong place (another cluster, a provider serving stale
  # state), and the honest totals of zero accounts are $0.00 held against
  # $0.00 owed: "Solvent". That banner would be a wrong number, so it is never
  # shown. One :missing row beside :ok rows is still a plain fact about that
  # one contest and leaves the read :ok.
  #
  # Inside an :ok row, `pool_present: false` is the cluster saying the
  # prize-pool account does not exist. That IS an empty pool, stated by the
  # chain, so it reads 0 and the page says the account is absent.
  class ReserveReader
    FRESH_FOR = 45.seconds
    FAILURE_HOLD = 15.seconds
    LAST_GOOD_KEPT = 30.days
    # The most seconds one page load may spend on the chain read, wire time
    # included (the gem bounds only its sleeps and allows a 30 s socket read).
    READ_TIMEOUT = 8
    # getMultipleAccounts takes at most 100 addresses. A contest's two
    # accounts always ride the same call.
    BATCH = 100
    COMMITMENT = "confirmed".freeze
    # ONE READER AT A TIME on a cold cache. Eight page loads that arrive
    # together all miss the cache; without this each one calls the provider.
    # The first takes the lock and reads; the rest wait for its answer and
    # serve it. The lock outlives the longest read (every slice at its
    # timeout would be longer than a page should wait anyway), and a waiter
    # that gets no answer inside LOCK_WAIT reads for itself: a lost lock
    # holder must never leave the page with nothing.
    READ_LOCK_FOR = 30.seconds
    LOCK_WAIT = READ_TIMEOUT + 2
    LOCK_POLL = 0.1
    # One ErrorLog per window, however many reads fail inside it.
    ERROR_LOG_EVERY = 10.minutes

    CACHE_PREFIX = "proof_of_reserves/v1".freeze
    LAST_GOOD_KEY = "#{CACHE_PREFIX}/last_good_at".freeze
    ERROR_LOGGED_KEY = "#{CACHE_PREFIX}/error_logged".freeze

    TOKEN_PROGRAM = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA".freeze
    TOKEN_ACCOUNT_LEN = 165
    # sha256("account:Contest")[0, 8], pinned to the IDL by the unit test.
    CONTEST_DISCRIMINATOR = Digest::SHA256.digest("account:Contest")[0, 8].freeze
    # A Contest account with no payouts: discriminator, three 32-byte keys,
    # season u32, prize u64, two [u64;16], two u32, status u8, the payout
    # count u32, bump u8, two i64 timestamps and 16 reserved bytes.
    CONTEST_MIN_LEN = 8 + 32 * 3 + 4 + 8 + 8 * 16 * 2 + 4 + 4 + 1 + 4 + 1 + 8 + 8 + 16
    # Statuses whose prize is still owed from the pool.
    OWING_STATUSES = %w[Open Locked].freeze

    class Unreadable < StandardError; end

    # What the page asks about one contest.
    Target = Struct.new(:slug, :contest_pda, :prize_pool_pda, keyword_init: true)

    def self.snapshot(targets, **options)
      new(**options).snapshot(targets)
    end

    def self.cache_key(targets)
      addresses = targets.flat_map { |t| [t.contest_pda, t.prize_pool_pda] }.sort
      "#{CACHE_PREFIX}/#{Config::NETWORK}/#{Digest::SHA256.hexdigest(addresses.join(','))[0, 32]}"
    end

    def initialize(client: nil, cache: Rails.cache, clock: -> { Time.current }, sleeper: ->(seconds) { sleep(seconds) })
      @client = client
      @cache = cache
      @clock = clock
      @sleeper = sleeper
    end

    # The cached answer when one is fresh, else a new read. Never raises.
    def snapshot(targets)
      return ReserveSnapshot.new(status: :ok, rows: {}, read_at: @clock.call, last_good_at: nil) if targets.empty?

      key = self.class.cache_key(targets)
      cached = @cache.read(key)
      return ReserveSnapshot.from_h(cached) if cached.is_a?(Hash)

      lock = "#{key}/reading"
      unless @cache.write(lock, true, unless_exist: true, expires_in: READ_LOCK_FOR)
        answered = await_reader(key)
        return answered if answered
      end

      begin
        fresh = read(targets)
        @cache.write(key, fresh.to_h, expires_in: fresh.complete? ? FRESH_FOR : FAILURE_HOLD)
        fresh
      ensure
        @cache.delete(lock)
      end
    end

    # One uncached read of the chain. Never raises.
    def read(targets)
      now = @clock.call
      rows = {}
      errors = []
      targets.each_slice(BATCH / 2) do |slice|
        rows.merge!(read_slice(slice))
      rescue StandardError => e
        errors << e
        slice.each { |t| rows[t.contest_pda] = unreadable("The chain could not be read.") }
      end

      unreadable = rows.values.count { |row| row[:state] == :unreadable }
      status = if rows.values.none? { |row| row[:state] == :ok } then :unavailable
      elsif unreadable.positive? then :partial
      else :ok
      end
      unless status == :ok
        report(errors.first || Unreadable.new(
          unreadable.zero? ? "none of #{rows.length} listed Contest account(s) was found" : "#{unreadable} account(s) unreadable"
        ))
      end

      @cache.write(LAST_GOOD_KEY, now, expires_in: LAST_GOOD_KEPT) if status == :ok
      ReserveSnapshot.new(status: status, rows: rows, read_at: now,
                          last_good_at: status == :ok ? now : @cache.read(LAST_GOOD_KEY))
    end

    private

    def client
      @client ||= Config.client
    end

    # Another request holds the read. Its answer, or nil when none came.
    def await_reader(key)
      waited = 0.0
      while waited < LOCK_WAIT
        @sleeper.call(LOCK_POLL)
        waited += LOCK_POLL
        cached = @cache.read(key)
        return ReserveSnapshot.from_h(cached) if cached.is_a?(Hash)
      end
      nil
    end

    def read_slice(slice)
      addresses = slice.flat_map { |t| [t.contest_pda, t.prize_pool_pda] }
      values = Timeout.timeout(READ_TIMEOUT) { fetch(addresses) }
      slice.each_with_index.to_h do |target, i|
        [target.contest_pda, row_for(target, values[2 * i], values[2 * i + 1])]
      end
    end

    # `call` is private in the gem, which names no getMultipleAccounts.
    def fetch(addresses)
      result = client.send(:call, "getMultipleAccounts", [addresses, { encoding: "base64", commitment: COMMITMENT }])
      values = result.is_a?(Hash) ? result["value"] : nil
      unless values.is_a?(Array) && values.length == addresses.length
        raise Unreadable, "getMultipleAccounts answered without #{addresses.length} values"
      end

      values
    end

    def row_for(target, contest_value, pool_value)
      return { state: :missing, reason: "Contest account not found on chain." } if contest_value.nil?

      contest = decode_contest(target, contest_value)
      pool = decode_pool(pool_value)
      { state: :ok, contest: contest, pool_base_units: pool || 0, pool_present: !pool.nil? }
    rescue StandardError => e
      Rails.logger.warn("[proof-of-reserves] #{target.slug} unreadable: #{Config.redact_message(e.message)}")
      unreadable("This contest's accounts could not be read.")
    end

    def decode_contest(target, value)
      data = account_data(value, owner: Config::PROGRAM_ID)
      raise Unreadable, "not a Contest account" unless data.byteslice(0, 8) == CONTEST_DISCRIMINATOR
      raise Unreadable, "Contest account is #{data.bytesize} bytes, too short to decode" if data.bytesize < CONTEST_MIN_LEN

      # THE ADDRESS AND THE POOL ARE TIED HERE. The Contest address comes
      # from the database (contests.onchain_contest_id) and the prize-pool
      # address is derived from the slug. Nothing else makes them the same
      # contest: a row pointing at another contest's account would show that
      # contest's prize beside this contest's pool. The account stores its own
      # id, sha256(slug), in its first field, and the pool's seed is that same
      # hash, so one comparison ties all three.
      unless data.byteslice(8, 32) == Digest::SHA256.digest(target.slug.to_s)
        raise Unreadable, "Contest account belongs to another contest"
      end

      decoded = Vault.decode_contest(data, target.contest_pda)
      raise Unreadable, "unknown contest status" if decoded[:status] == "Unknown"
      if data.bytesize < CONTEST_MIN_LEN + 8 * decoded[:payout_base_units].length
        raise Unreadable, "payout list runs past the Contest account"
      end

      {
        status: decoded[:status],
        season_id: decoded[:season_id],
        prize_base_units: decoded[:prize_pool],
        entry_fee_base_units: decoded[:entry_fee],
        max_entries: decoded[:max_entries],
        current_entries: decoded[:current_entries],
        payout_base_units: decoded[:payout_base_units]
      }
    end

    # nil when the cluster says the token account does not exist.
    def decode_pool(value)
      return nil if value.nil?

      data = account_data(value, owner: TOKEN_PROGRAM)
      raise Unreadable, "prize pool is #{data.bytesize} bytes, not a token account" unless data.bytesize == TOKEN_ACCOUNT_LEN
      raise Unreadable, "prize pool holds another mint" unless Keypair.encode_base58(data.byteslice(0, 32)) == Config::USDC_MINT

      data.byteslice(64, 8).unpack1("Q<")
    end

    def account_data(value, owner:)
      raise Unreadable, "account answer is not an object" unless value.is_a?(Hash)
      raise Unreadable, "account is owned by another program" unless value["owner"] == owner

      encoded, encoding = value["data"]
      raise Unreadable, "account data is not base64" unless encoded.is_a?(String) && encoding == "base64"

      Base64.strict_decode64(encoded)
    end

    def unreadable(reason)
      { state: :unreadable, reason: reason }
    end

    # The provider's error text can carry its URL, so it is redacted before it
    # is logged anywhere.
    def report(error)
      message = Config.redact_message("#{error.class}: #{error.message}")
      Rails.logger.warn("[proof-of-reserves] read failed: #{message}")
      return if @cache.read(ERROR_LOGGED_KEY)

      @cache.write(ERROR_LOGGED_KEY, true, expires_in: ERROR_LOG_EVERY)
      logged = Unreadable.new("proof-of-reserves read failed: #{message}")
      logged.set_backtrace(error.backtrace || caller)
      ErrorLog.capture!(logged)
    rescue StandardError => e
      Rails.logger.warn("[proof-of-reserves] could not record the failure: #{e.class}")
    end
  end
end

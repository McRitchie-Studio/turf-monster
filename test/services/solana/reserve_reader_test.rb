require "test_helper"
require "support/reserve_fixtures"

# [unit] Solana::ReserveReader reads /proof-of-reserves' accounts on the
# server, in one batched call, and never turns a failed read into a number.
class Solana::ReserveReaderTest < ActiveSupport::TestCase
  include ReserveFixtures

  NOW = Time.utc(2026, 12, 30, 18, 0, 0)

  setup do
    @cache = ActiveSupport::Cache::MemoryStore.new
    @now = NOW
    @a = target("alpha")
    @b = target("bravo")
  end

  def reader(client)
    Solana::ReserveReader.new(client: client, cache: @cache, clock: -> { @now })
  end

  def funded(*targets, pool: 150_000_000)
    targets.flat_map { |t| [[t.contest_pda, contest_account(slug: t.slug)], [t.prize_pool_pda, pool_account(pool)]] }.to_h
  end

  def silence_error_log(&block)
    ErrorLog.stub(:capture!, nil, &block)
  end

  test "every listed contest is read in ONE getMultipleAccounts call" do
    client = ReserveFixtures::Client.new(funded(@a, @b))
    snapshot = reader(client).snapshot([@a, @b])

    assert_equal 1, client.calls.length
    method, (addresses, config) = client.calls.first
    assert_equal "getMultipleAccounts", method
    assert_equal [@a.contest_pda, @a.prize_pool_pda, @b.contest_pda, @b.prize_pool_pda], addresses
    assert_equal({ encoding: "base64", commitment: "confirmed" }, config)

    assert_equal :ok, snapshot.status
    row = snapshot.row(@a.contest_pda)
    assert_equal :ok, row[:state]
    assert_equal 150_000_000, row[:pool_base_units]
    assert row[:pool_present]
    assert_equal({ status: "Open", season_id: 7, prize_base_units: 150_000_000, entry_fee_base_units: 19_000_000,
                   max_entries: 30, current_entries: 12, payout_base_units: [100_000_000, 50_000_000] }, row[:contest])
    assert_equal 300_000_000, snapshot.reserves_base_units
    assert_equal 300_000_000, snapshot.obligations_base_units
    assert_equal :solvent, snapshot.solvency
    assert_equal NOW, snapshot.read_at
    assert_equal NOW, snapshot.last_good_at
  end

  test "the reader goes through the app's configured RPC provider" do
    client = ReserveFixtures::Client.new(funded(@a))
    built = []
    Solana::Config.stub(:client, ->(*args, **opts) { built << [args, opts]; client }) do
      Solana::ReserveReader.new(cache: @cache).snapshot([@a])
    end
    assert_equal [[[], {}]], built, "the reader built its client some other way than Solana::Config.client"
    assert_equal 1, client.calls.length
  end

  test "a fresh answer is served from the cache; the provider is called again only after it expires" do
    client = ReserveFixtures::Client.new(funded(@a))
    3.times { reader(client).snapshot([@a]) }
    assert_equal 1, client.calls.length

    travel Solana::ReserveReader::FRESH_FOR + 1.second do
      assert_equal :ok, reader(client).snapshot([@a]).status
    end
    assert_equal 2, client.calls.length
  end

  test "a pool short of its prize reads short, in integers" do
    snapshot = reader(ReserveFixtures::Client.new(funded(@a, pool: 149_999_999))).snapshot([@a])
    assert_equal :short, snapshot.solvency
    assert_equal false, snapshot.covered?(@a.contest_pda)
  end

  test "a settled or cancelled contest is neither a reserve nor an obligation" do
    accounts = funded(@a).merge(@b.contest_pda => contest_account(slug: "bravo", status: "Cancelled"), @b.prize_pool_pda => nil)
    snapshot = reader(ReserveFixtures::Client.new(accounts)).snapshot([@a, @b])
    assert_equal :ok, snapshot.status
    assert_equal 150_000_000, snapshot.obligations_base_units
    assert_equal :solvent, snapshot.solvency
  end

  test "a prize-pool account the cluster says is absent reads 0 and says it is absent" do
    accounts = { @a.contest_pda => contest_account, @a.prize_pool_pda => nil }
    snapshot = reader(ReserveFixtures::Client.new(accounts)).snapshot([@a])
    row = snapshot.row(@a.contest_pda)
    assert_equal :ok, row[:state]
    assert_equal 0, row[:pool_base_units]
    assert_equal false, row[:pool_present]
    assert_equal :short, snapshot.solvency
  end

  test "a Contest account the cluster says is absent is missing, not unreadable" do
    accounts = funded(@a).merge(@b.contest_pda => nil, @b.prize_pool_pda => nil)
    snapshot = reader(ReserveFixtures::Client.new(accounts)).snapshot([@a, @b])
    assert_equal :missing, snapshot.row(@b.contest_pda)[:state]
    assert_equal :ok, snapshot.status
    assert_equal 150_000_000, snapshot.reserves_base_units
  end

  # --- no account found at all (turf-wallet-flows-server-broadcast) ---

  test "every listed Contest account absent is unavailable, never Solvent at zero" do
    accounts = { @a.contest_pda => nil, @a.prize_pool_pda => nil, @b.contest_pda => nil, @b.prize_pool_pda => nil }
    logged = []
    snapshot = ErrorLog.stub(:capture!, ->(error) { logged << error.message }) do
      reader(ReserveFixtures::Client.new(accounts)).snapshot([@a, @b])
    end

    assert_equal :unavailable, snapshot.status
    assert snapshot.none_found?
    assert_equal :unknown, snapshot.solvency, "zero held against zero owed would read Solvent"
    assert_nil snapshot.reserves_base_units
    assert_nil snapshot.obligations_base_units
    assert_equal :missing, snapshot.row(@a.contest_pda)[:state], "each row still says what the cluster said"
    assert_equal 0, snapshot.unreadable_count
    assert_equal 1, logged.length, "a read that found nothing is reported"
    assert_match(/none of 2 listed Contest account/, logged.first)
    assert_nil @cache.read(Solana::ReserveReader::LAST_GOOD_KEY), "and it is not a good read"
  end

  test "a missing contest beside an unreadable one is unavailable: there is no good row" do
    accounts = { @a.contest_pda => nil, @b.contest_pda => "oops" }
    snapshot = silence_error_log { reader(ReserveFixtures::Client.new(accounts)).snapshot([@a, @b]) }

    assert_equal :unavailable, snapshot.status
    assert_not snapshot.none_found?
    assert_equal :unknown, snapshot.solvency
  end

  # --- the address and the pool are the same contest ---

  test "a Contest account that names another contest is unreadable, never that contest's prize" do
    # The database column points alpha's row at bravo's account: owned by the
    # program, the right shape, a real prize. Only its own id gives it away.
    accounts = funded(@a).merge(@a.contest_pda => contest_account(slug: "bravo", prize: 1))
    snapshot = silence_error_log { reader(ReserveFixtures::Client.new(accounts)).snapshot([@a]) }

    assert_equal :unreadable, snapshot.row(@a.contest_pda)[:state]
    assert_equal :unavailable, snapshot.status
    assert_nil snapshot.reserves_base_units
    assert_nil snapshot.covered?(@a.contest_pda)
  end

  test "the id the reader compares is the one the prize-pool address is derived from" do
    slug = "tie-check"
    vault = Solana::Vault.new
    id = Digest::SHA256.digest(slug)
    program = Solana::Keypair.decode_base58(Solana::Config::PROGRAM_ID)

    assert_equal Solana::Transaction.find_pda(["prize_pool".b, id], program), vault.prize_pool_pda(slug)
    assert_equal Solana::Transaction.find_pda(["contest".b, id], program), vault.contest_pda(slug)
    assert_equal id, contest_bytes(slug: slug).byteslice(8, 32)
  end

  # --- one reader on a cold cache ---

  test "eight cold loads at once make one provider call" do
    accounts = funded(@a)
    slow = ReserveFixtures::Client.new(answer: lambda do |params|
      sleep 0.3
      { "value" => params.first.map { |address| accounts[address] } }
    end)

    snapshots = Array.new(8) do
      Thread.new { Solana::ReserveReader.new(client: slow, cache: @cache, clock: -> { @now }).snapshot([@a]) }
    end.map(&:value)

    assert_equal 1, slow.calls.length, "seven of the eight waited for the first one's answer"
    assert_equal [:ok] * 8, snapshots.map(&:status)
    assert_equal [150_000_000] * 8, snapshots.map(&:reserves_base_units)
  end

  test "a reader that waits serves the answer the lock holder wrote" do
    key = Solana::ReserveReader.cache_key([@a])
    @cache.write("#{key}/reading", true)
    held = Solana::ReserveSnapshot.new(status: :ok, rows: {}, read_at: @now, last_good_at: @now)
    naps = 0
    sleeper = lambda do |_seconds|
      naps += 1
      @cache.write(key, held.to_h) if naps == 3
    end
    client = ReserveFixtures::Client.new(funded(@a))

    snapshot = Solana::ReserveReader.new(client: client, cache: @cache, clock: -> { @now }, sleeper: sleeper).snapshot([@a])

    assert_equal 3, naps
    assert_empty client.calls
    assert_equal held.to_h, snapshot.to_h
  end

  test "a waiter whose lock holder never answers reads for itself" do
    key = Solana::ReserveReader.cache_key([@a])
    @cache.write("#{key}/reading", true)
    waited = 0.0
    client = ReserveFixtures::Client.new(funded(@a))

    snapshot = Solana::ReserveReader.new(client: client, cache: @cache, clock: -> { @now },
                                         sleeper: ->(seconds) { waited += seconds }).snapshot([@a])

    assert_in_delta Solana::ReserveReader::LOCK_WAIT, waited, 0.2
    assert_equal 1, client.calls.length, "a lost lock holder never leaves the page with nothing"
    assert_equal :ok, snapshot.status
  end

  test "the lock is released after the read, failed or not" do
    key = Solana::ReserveReader.cache_key([@a])
    reader(ReserveFixtures::Client.new(funded(@a))).snapshot([@a])
    assert_nil @cache.read("#{key}/reading")

    @cache.clear
    silence_error_log { reader(ReserveFixtures::Client.new(raises: Errno::ECONNREFUSED.new)).snapshot([@a]) }
    assert_nil @cache.read("#{key}/reading")
  end

  # --- partial failure ---

  test "one unreadable contest makes the read partial: its row has no number and there are no totals" do
    accounts = funded(@a, @b).merge(@b.prize_pool_pda => pool_account(150_000_000, owner: "11111111111111111111111111111111"))
    snapshot = silence_error_log { reader(ReserveFixtures::Client.new(accounts)).snapshot([@a, @b]) }

    assert_equal :partial, snapshot.status
    assert_equal :ok, snapshot.row(@a.contest_pda)[:state]
    assert_equal({ state: :unreadable, reason: "This contest's accounts could not be read." }, snapshot.row(@b.contest_pda))
    assert_equal 1, snapshot.unreadable_count
    assert_nil snapshot.reserves_base_units
    assert_nil snapshot.obligations_base_units
    assert_equal :unknown, snapshot.solvency
    assert_nil snapshot.covered?(@b.contest_pda)
    assert_nil snapshot.last_good_at
  end

  test "an account of the wrong shape is unreadable, never a number" do
    wrong = {
      "contest owned by another program" => { @a.contest_pda => contest_account(owner: Solana::ReserveReader::TOKEN_PROGRAM) },
      "contest with another discriminator" => { @a.contest_pda => account("\x01".b * 500, owner: Solana::Config::PROGRAM_ID) },
      "contest cut short" => { @a.contest_pda => account(contest_bytes.byteslice(0, 200), owner: Solana::Config::PROGRAM_ID) },
      "contest whose payouts run past its end" => { @a.contest_pda => account(contest_bytes.byteslice(0, contest_bytes.bytesize - 8), owner: Solana::Config::PROGRAM_ID) },
      "contest with an unknown status" => { @a.contest_pda => account(contest_bytes.tap { |b| b.setbyte(8 + 96 + 4 + 8 + 256 + 8, 9) }, owner: Solana::Config::PROGRAM_ID) },
      "contest data not base64" => { @a.contest_pda => contest_account.merge("data" => ["%%%", "base64"]) },
      "contest answer not an object" => { @a.contest_pda => "oops" },
      "pool of another mint" => { @a.prize_pool_pda => pool_account(1, mint: Solana::ReserveReader::TOKEN_PROGRAM) },
      "pool of the wrong length" => { @a.prize_pool_pda => account("\x00".b * 72, owner: Solana::ReserveReader::TOKEN_PROGRAM) },
      "pool sent as parsed JSON" => { @a.prize_pool_pda => pool_account(1).merge("data" => { "parsed" => {} }) }
    }
    wrong.each do |name, override|
      @cache.clear
      snapshot = silence_error_log { reader(ReserveFixtures::Client.new(funded(@a).merge(override))).snapshot([@a]) }
      assert_equal :unreadable, snapshot.row(@a.contest_pda)[:state], name
      assert_equal :unavailable, snapshot.status, name
      assert_nil snapshot.reserves_base_units, name
    end
  end

  # --- provider down ---

  test "a provider that is down is unavailable, with the time of the last good read" do
    assert_equal :ok, reader(ReserveFixtures::Client.new(funded(@a))).snapshot([@a]).status

    @now = NOW + 5.minutes
    @cache.delete(Solana::ReserveReader.cache_key([@a]))
    [Solana::Client::HttpError.new("Too many requests", code: 429), Errno::ECONNREFUSED.new, Timeout::Error.new,
     Solana::Deadline::Exceeded.new, Solana::Client::RpcError.new("Network error: timed out")].each do |error|
      @cache.delete(Solana::ReserveReader.cache_key([@a]))
      snapshot = silence_error_log { reader(ReserveFixtures::Client.new(raises: error)).snapshot([@a]) }
      assert_equal :unavailable, snapshot.status, error.class.name
      assert_equal :unreadable, snapshot.row(@a.contest_pda)[:state]
      assert_nil snapshot.reserves_base_units
      assert_equal :unknown, snapshot.solvency
      assert_equal NOW, snapshot.last_good_at, "the last good read's time was lost"
      assert_equal NOW + 5.minutes, snapshot.read_at
    end
  end

  test "a failed read is held briefly, so an outage is not hammered, then tried again" do
    down = ReserveFixtures::Client.new(raises: Errno::ECONNREFUSED.new)
    silence_error_log { 3.times { reader(down).snapshot([@a]) } }
    assert_equal 1, down.calls.length

    up = ReserveFixtures::Client.new(funded(@a))
    assert_equal :unavailable, reader(up).snapshot([@a]).status, "still inside the hold"
    travel Solana::ReserveReader::FAILURE_HOLD + 1.second do
      assert_equal :ok, reader(up).snapshot([@a]).status
    end
  end

  test "a failure is logged once per window, with the provider's credential redacted" do
    keyed = "https://rpc.example.test/?api-key=SECRETSECRETSECRETSECRET"
    error = Solana::Client::RpcError.new("Network error: could not reach #{keyed}")
    captured = []
    logged = []
    Solana::Config.stub(:redact_message, ->(text, **) { text.gsub("SECRETSECRETSECRETSECRET", "***") }) do
      ErrorLog.stub(:capture!, ->(e) { captured << e }) do
        Rails.logger.stub(:warn, ->(line) { logged << line }) do
          2.times do
            @cache.delete(Solana::ReserveReader.cache_key([@a]))
            reader(ReserveFixtures::Client.new(raises: error)).snapshot([@a])
          end
        end
      end
    end
    assert_equal 1, captured.length, "one ErrorLog per window"
    assert_includes captured.first.message, "RpcError"
    (captured.map(&:message) + logged).each { |text| assert_not_includes text, "SECRETSECRET" }
    assert_equal 2, logged.grep(/read failed/).length
  end

  # --- malformed answer ---

  test "a malformed answer from the provider is unavailable" do
    answers = {
      "nil" => ->(_) { nil },
      "no value key" => ->(_) { { "context" => { "slot" => 1 } } },
      "value is not a list" => ->(_) { { "value" => "nope" } },
      "fewer values than addresses" => ->(params) { { "value" => [contest_account] * (params.first.length - 1) } },
      "an HTML page" => ->(_) { "<html>Bad gateway</html>" }
    }
    answers.each do |name, answer|
      @cache.clear
      snapshot = silence_error_log { reader(ReserveFixtures::Client.new(answer: answer)).snapshot([@a, @b]) }
      assert_equal :unavailable, snapshot.status, name
      assert_equal 2, snapshot.unreadable_count, name
      assert_nil snapshot.reserves_base_units, name
    end
  end

  # --- batching and cache shape ---

  test "more contests than one call holds are split, a contest's two accounts together" do
    targets = (1..51).map { |i| target("c#{i}") }
    client = ReserveFixtures::Client.new(funded(*targets))
    snapshot = reader(client).snapshot(targets)
    assert_equal [100, 2], client.calls.map { |_, (addresses, _)| addresses.length }
    assert_equal :ok, snapshot.status
    assert_equal 51 * 150_000_000, snapshot.reserves_base_units
  end

  test "one failed call leaves the other call's contests read" do
    targets = (1..51).map { |i| target("c#{i}") }
    accounts = funded(*targets)
    answer = lambda do |params|
      raise Errno::ECONNREFUSED if params.first.length == 2

      { "value" => params.first.map { |address| accounts[address] } }
    end
    snapshot = silence_error_log { reader(ReserveFixtures::Client.new(answer: answer)).snapshot(targets) }
    assert_equal :partial, snapshot.status
    assert_equal 1, snapshot.unreadable_count
    assert_equal :ok, snapshot.row(targets.first.contest_pda)[:state]
  end

  test "no listed contest reads nothing and calls nothing" do
    client = ReserveFixtures::Client.new
    snapshot = reader(client).snapshot([])
    assert_equal :ok, snapshot.status
    assert_empty client.calls
    assert_equal 0, snapshot.reserves_base_units
  end

  test "a new contest is a new cache key" do
    assert_not_equal Solana::ReserveReader.cache_key([@a]), Solana::ReserveReader.cache_key([@a, @b])
    assert_equal Solana::ReserveReader.cache_key([@a, @b]), Solana::ReserveReader.cache_key([@b, @a])
  end

  test "a snapshot survives the cache's serializer" do
    snapshot = reader(ReserveFixtures::Client.new(funded(@a))).snapshot([@a])
    copy = Solana::ReserveSnapshot.from_h(Marshal.load(Marshal.dump(snapshot.to_h)))
    assert_equal snapshot.to_h, copy.to_h
  end

  test "the Contest discriminator and decoder match the pinned IDL" do
    idl = JSON.parse(Rails.root.join("config/turf_vault.v026.idl.json").read)
    pinned = idl.fetch("accounts").find { |a| a["name"] == "Contest" }.fetch("discriminator")
    assert_equal pinned, Solana::ReserveReader::CONTEST_DISCRIMINATOR.bytes
    assert_equal Solana::ReserveReader::CONTEST_MIN_LEN + 16, contest_bytes.bytesize
  end
end

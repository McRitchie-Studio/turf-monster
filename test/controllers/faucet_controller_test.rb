require "test_helper"
require "minitest/mock"

class FaucetControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:sam)          # has web3_solana_address (phantom wallet)
    @user_no_wallet = users(:alex) # no solana wallet
  end

  # --- show ---

  test "show is accessible without login" do
    get faucet_path
    assert_response :success
    assert_select "h1", /Devnet Faucet/
  end

  test "show displays claim button when logged in with wallet" do
    log_in_as(@user)
    get faucet_path
    assert_response :success
    assert_select "button", /Claim/
  end

  test "show displays connect wallet CTA when logged in without wallet" do
    log_in_as(@user_no_wallet)
    get faucet_path
    assert_response :success
    assert_select "a[href=?]", account_path
  end

  test "show displays sign-in CTA when not logged in" do
    get faucet_path
    assert_response :success
    assert_select "a[href=?]", signin_path
  end

  # --- claim ---

  test "claim requires login" do
    post faucet_path, params: { amount: 50 }, as: :json
    assert_response :unauthorized
    json = JSON.parse(response.body)
    assert_equal false, json["success"]
  end

  # [integration] FaucetController#claim creates the wallet's token account
  # itself, for the same wallet, BEFORE it mints. e2e/devnet-smoke.spec.js used
  # to sleep 5s before a claim "for EnsureAtaJob to create the token account";
  # that job left signup (OPSEC-044) and nothing creates the account in the
  # background now. This ordering is half the guarantee the spec relies on in
  # its place. The vault is stubbed here, so the other half, that the mint can
  # see the new account at all, is the RPC commitment pinned in
  # test/services/solana/vault_faucet_commitment_test.rb.
  test "claim creates the token account for the same wallet before it mints" do
    log_in_as(@user)

    calls = []
    vault = Object.new
    vault.define_singleton_method(:ensure_ata) do |wallet, mint:|
      calls << [:ensure_ata, wallet, mint]
      { ata: "fake_ata", created: true, signature: "ata_sig" }
    end
    vault.define_singleton_method(:mint_spl) do |amount, mint:, to:|
      calls << [:mint_spl, to, mint]
      { signature: "fake_tx_after_ata" }
    end

    Solana::Vault.stub :new, vault do
      post faucet_path, params: { amount: 50 }, as: :json
    end

    assert_response :success
    wallet = @user.solana_address
    assert_equal [[:ensure_ata, wallet, Solana::Config::USDC_MINT], [:mint_spl, wallet, Solana::Config::USDC_MINT]], calls
  end

  # 2.01 is a value Float parsing and the float base-unit formula both cut
  # short ($2.00, then 2_009_999): the mint and the log carry it exactly.
  test "claim of $2.01 mints exactly 2_010_000 base units and logs 201 cents" do
    log_in_as(@user)

    mock_vault = Minitest::Mock.new
    mock_vault.expect :ensure_ata, { ata: "fake_ata", created: false, signature: nil }, [String], mint: String
    mock_vault.expect :mint_spl, { signature: "fake_tx_exact" }, [2_010_000], mint: String, to: String

    Solana::Vault.stub :new, mock_vault do
      post faucet_path, params: { amount: "2.01" }, as: :json
    end

    assert_response :success
    assert_equal "2.01", JSON.parse(response.body)["amount"]
    assert_equal 2_01, TransactionLog.find_by(onchain_tx: "fake_tx_exact").amount_cents
    mock_vault.verify
  end

  test "claim mints USDC and creates transaction log" do
    log_in_as(@user)

    mock_vault = Minitest::Mock.new
    mock_vault.expect :ensure_ata, { ata: "fake_ata", created: false, signature: nil }, [String], mint: String
    mock_vault.expect :mint_spl, { signature: "fake_tx_sig" }, [Integer], mint: String, to: String

    Solana::Vault.stub :new, mock_vault do
      assert_difference "TransactionLog.count", 1 do
        post faucet_path, params: { amount: 50 }, as: :json
      end
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal true, json["success"]
    assert_equal "fake_tx_sig", json["tx"]

    txn = TransactionLog.last
    assert_equal "faucet", txn.transaction_type
    assert_equal 50_00, txn.amount_cents
    assert_equal "credit", txn.direction
    assert_equal @user, txn.user
  end

  test "claim rejects zero amount" do
    log_in_as(@user)

    assert_no_difference "TransactionLog.count" do
      post faucet_path, params: { amount: 0 }, as: :json
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_match /between \$1 and \$500/, json["error"]
  end

  test "claim rejects amount over 500" do
    log_in_as(@user)

    assert_no_difference "TransactionLog.count" do
      post faucet_path, params: { amount: 501 }, as: :json
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_match /between \$1 and \$500/, json["error"]
  end

  test "claim rejects negative amount" do
    log_in_as(@user)

    assert_no_difference "TransactionLog.count" do
      post faucet_path, params: { amount: -10 }, as: :json
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_match /between \$1 and \$500/, json["error"]
  end

  # --- OPSEC-020 production guard ---
  #
  # Regression: QA Heroku apps set no RAILS_ENV, so they boot as Rails
  # production. The guard used to ask Rails.env.production? directly, which
  # answered TRUE on QA and refused every claim there — observed live on
  # qa.turfmonster.media as POST /faucet -> 422 "Faucet is production-disabled",
  # with zero faucet TransactionLog rows in the app's whole history. The guard
  # now asks AppFlags.live_production?, which QA_ENV=true excludes.
  #
  # The whole point of this pair is that Rails.env is production in BOTH cases
  # and only QA_ENV differs — a test that just ran in the test env would pass
  # against the old code too.

  # Every var Solana::Config REQUIRES in production is set alongside the
  # Rails.env stub, because a production app cannot BOOT without them: the
  # constants raise on absence (OPSEC-012 and siblings — SOLANA_PROGRAM_ID,
  # SOLANA_NETWORK, and now SOLANA_RPC_URL). Config resolves them at LOAD time,
  # so a request that loads it lazily inside this block would raise; without
  # these the simulation models a production app that cannot exist.
  #
  # This is the trap that hides in CI: config/environments/test.rb sets
  # `eager_load = ENV["CI"].present?`, so in CI everything is already loaded at
  # boot and a missing var here is INVISIBLE, while locally (lazy autoload) it
  # raises. The test below asserts this list against config.rb's own source, so
  # a fourth required var cannot land without this helper learning about it.
  #
  # Values reproduce the live QA app (SOLANA_NETWORK=devnet), except the RPC,
  # which is the hermetic black hole CI pins for e2e — nothing here should reach
  # a network, and only the var's PRESENCE is load-bearing.
  PRODUCTION_ENV_STUB = {
    "SOLANA_NETWORK"    => "devnet",
    "SOLANA_RPC_URL"    => "http://127.0.0.1:9",
    "SOLANA_PROGRAM_ID" => "EQGFJAcABtDb6VXtiijTjZ6cE2UqdvhnqJvoharJbpMJ"
  }.freeze

  def with_production_env
    originals = PRODUCTION_ENV_STUB.keys.to_h { |var| [var, ENV[var]] }
    PRODUCTION_ENV_STUB.each { |var, value| ENV[var] = value }
    Rails.stub(:env, ActiveSupport::StringInquirer.new("production")) { yield }
  ensure
    originals&.each { |var, value| value.nil? ? ENV.delete(var) : ENV[var] = value }
  end

  test "with_production_env sets every var Solana::Config requires in production" do
    source   = Rails.root.join("app/services/solana/config.rb").read
    # Scan CODE, not prose. This used to scan the whole file, and when
    # SOLANA_NETWORK moved to the `.presence` idiom the count stayed at 3 only
    # because a COMMENT quotes the retired `ENV.fetch(k) { raise }` form
    # verbatim — the completeness guard was passing on a comment while measuring
    # two real call sites. Strip full-line comments, and recognise BOTH idioms,
    # so a var counts here only while it really is required in production.
    code     = source.lines.grep_v(/^\s*#/).join
    required = code.scan(/ENV\.fetch\("(\w+)"\) \{ raise|ENV\["(\w+)"\]\.presence\s*\|\|\s*raise/)
                   .flatten.compact

    assert_operator required.size, :>=, 3,
                    "expected the production-required env vars to still be declared in config.rb " \
                    "as raising ENV.fetch calls or `.presence || raise` — in CODE, not in a comment"

    # The ambient env must be CLEARED first, or this measures the shell instead
    # of the helper. Measured: dotenv loads .env in dev/test and it sets
    # SOLANA_RPC_URL and SOLANA_PROGRAM_ID, so deleting a var from
    # PRODUCTION_ENV_STUB left this test GREEN locally until the delete below was
    # added. CI's unit job (.github/workflows/ci.yml) exports only
    # SOLANA_ADMIN_KEY, so the two environments disagree about what is ambient —
    # which is exactly why this test controls it rather than trusting it.
    before = required.to_h { |var| [var, ENV.delete(var)] }

    with_production_env do
      required.each do |var|
        assert ENV[var].present?,
               "#{var} raises when unset in production but with_production_env does not set it — " \
               "this simulation models a production app that cannot boot (add it to PRODUCTION_ENV_STUB)"
      end
    end

    required.each do |var|
      assert_nil ENV[var],
                 "with_production_env must restore #{var} to what it found — a leak would silently re-point the rest of the suite"
    end
  ensure
    before&.each { |var, value| value.nil? ? ENV.delete(var) : ENV[var] = value }
  end

  def with_qa_env(value)
    original = ENV["QA_ENV"]
    value.nil? ? ENV.delete("QA_ENV") : ENV["QA_ENV"] = value
    yield
  ensure
    original.nil? ? ENV.delete("QA_ENV") : ENV["QA_ENV"] = original
  end

  # The engine records device sessions in production but not under test, so a
  # plain log_in_as leaves a cookie with no session id. A production request
  # signs that cookie out: the engine's grace for such cookies
  # (Studio::UserSession.legacy_grace_until) ended 2026-12-08. See studio-engine
  # docs/DEVICE_SESSIONS.md, "Cookies from before this change".
  # Recording the sign-in gives the cookie the id a real one carries.
  def log_in_with_device_session(user)
    recorded = Studio::UserSession.record_in_test
    Studio::UserSession.record_in_test = true
    log_in_as(user)
  ensure
    Studio::UserSession.record_in_test = recorded
  end

  test "claim is refused on live production (Rails production, QA_ENV unset)" do
    log_in_with_device_session(@user)

    with_production_env do
      with_qa_env(nil) do
        assert_no_difference "TransactionLog.count" do
          post faucet_path, params: { amount: 50 }, as: :json
        end
      end
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal false, json["success"]
    assert_equal "Faucet is production-disabled", json["error"]
  end

  test "claim mints on a QA app (Rails production, QA_ENV=true)" do
    log_in_with_device_session(@user)

    mock_vault = Minitest::Mock.new
    mock_vault.expect :ensure_ata, { ata: "fake_ata", created: false, signature: nil }, [String], mint: String
    mock_vault.expect :mint_spl, { signature: "qa_tx_sig" }, [Integer], mint: String, to: String

    with_production_env do
      with_qa_env("true") do
        Solana::Vault.stub :new, mock_vault do
          assert_difference "TransactionLog.count", 1 do
            post faucet_path, params: { amount: 50 }, as: :json
          end
        end
      end
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal true, json["success"]
    assert_equal "qa_tx_sig", json["tx"]
    assert_equal "faucet", TransactionLog.last.transaction_type
  end
end

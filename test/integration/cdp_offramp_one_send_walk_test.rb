require "test_helper"

# The Phantom cash-out, walked the way the page walks it: prepare_send, the
# wallet signs, cosign_send, and then every retry the page can make.
#
# ONE RULE IS UNDER TEST. While the first transfer can still land, the server
# builds no second transfer and the house signs none. The money at risk is the
# player's own USDC, sent twice to their own Coinbase address.
#
# Taken from the review walk that found the defect (send-verdict-needs-confirmed):
# `OnchainSendVerdict#send_verdict` answered :failed for an error seen at ANY
# commitment. An error seen only at `processed` can sit on a fork that is later
# dropped, so prepare_send answered 200 and cosign_send house-signed a second
# transfer while the first could still land. The same walk also pins the other
# half of the rule: a send with no status is dead only when the chain's
# finalized block height is past its last valid height, never on the clock.
#
# Stubbed RPC only. No key, no cluster.
class CdpOfframpOneSendWalkTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  ERR = { "InstructionError" => [2, { "Custom" => 1 }] }.freeze
  LANDED = { "err" => nil, "confirmationStatus" => "confirmed" }.freeze
  FINAL = { "err" => nil, "confirmationStatus" => "finalized" }.freeze
  PROCESSED = { "err" => nil, "confirmationStatus" => "processed" }.freeze
  FAILED = { "err" => ERR, "confirmationStatus" => "confirmed" }.freeze
  FAILED_FINAL = { "err" => ERR, "confirmationStatus" => "finalized" }.freeze
  FAILED_PROCESSED = { "err" => ERR, "confirmationStatus" => "processed" }.freeze

  # The cluster's block height when the walk starts, and one far past any
  # ceiling a send made at that height can carry.
  HEIGHT = 10_000
  FAR_PAST = HEIGHT + 100_000

  setup do
    @user = users(:jordan)
    grant_managed_wallet!(@user)
    @to_address = Solana::Keypair.generate.address
    @prev = ENV["ENABLE_CDP_RAMP"]
    ENV["ENABLE_CDP_RAMP"] = "true"
  end

  teardown { @prev.nil? ? ENV.delete("ENABLE_CDP_RAMP") : ENV["ENABLE_CDP_RAMP"] = @prev }

  def create_ramp(**attrs)
    CdpRampTransaction.create!({ user: @user, direction: "offramp", wallet_address: Solana::Keypair.generate.address,
                                 wallet_mode: "web3", status: "cdp_created", to_address: @to_address,
                                 sell_amount_value: BigDecimal("19"), sell_amount_currency: "USDC",
                                 cashout_deadline_at: 25.minutes.from_now }.merge(attrs))
  end

  def token_account_info
    mint_bytes = Solana::Keypair.decode_base58(Solana::Config::USDC_MINT)
    { "value" => { "owner" => Cdp::OfframpDestination::TOKEN_PROGRAM_ID_B58,
                   "data" => [Base64.strict_encode64(mint_bytes + ("\x00" * 133).b), "base64"] } }
  end

  # `height: nil` makes every getBlockHeight read fail.
  def with_chain(statuses, status_raises:, height:, vault:, &block)
    fake = FakeSolanaClient.new(statuses, account_infos: { @to_address => token_account_info },
                                          status_raises: status_raises, block_height: height)
    Solana::Client.stub :new, ->(*) { fake } do
      Solana::Vault.stub(:new, vault, &block)
    end
  end

  def prepare(ramp, vault:, statuses: {}, status_raises: nil, height: HEIGHT)
    with_chain(statuses, status_raises: status_raises, height: height, vault: vault) do
      post cdp_offramp_prepare_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
    end
  end

  def cosign(ramp, vault:, statuses: {}, status_raises: nil, height: HEIGHT)
    with_chain(statuses, status_raises: status_raises, height: height, vault: vault) do
      post cdp_offramp_cosign_send_path, params: { partner_user_ref: ramp.partner_user_ref, signed_tx: "PHANTOM_SIGNED_WIRE" }, as: :json
    end
  end

  # prepare, sign, cosign: one transfer is out and the row is :sending.
  def first_send(ramp, vault)
    log_in_as @user
    prepare(ramp, vault: vault)
    assert_response :success, response.body
    cosign(ramp, vault: vault)
    assert_response :success, response.body
    ramp.reload
    assert ramp.sending?
    ramp.sent_signature
  end

  def assert_one_send_only(ramp, vault, sig, label)
    assert_equal 1, vault.offramp_unsigned_calls.size, "a second transfer was BUILT: #{label}"
    assert_equal 1, vault.offramp_cosign_calls.size, "a second transfer was HOUSE-SIGNED: #{label}"
    ramp.reload
    assert_equal sig, ramp.sent_signature, label
    assert ramp.sending?, label
    assert_equal 0, ramp.failed_send_count, label
  end

  test "the claim records a ceiling on the block height the send can land in" do
    ramp = create_ramp
    first_send(ramp, FakeVault.new)

    expected = HEIGHT + OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS + OnchainSendVerdict::BLOCKHASH_CEILING_MARGIN
    assert_equal expected, ramp.last_valid_block_height
  end

  test "while the first send can still land, prepare builds nothing and cosign signs nothing, in every such state" do
    ramp = create_ramp
    vault = FakeVault.new
    sig = first_send(ramp, vault)

    # [statuses, status read fault, block height, label]. Inside the
    # five-minute floor, so the height is past the ceiling in several rows to
    # prove it cannot overrule the floor or a status.
    could_still_land = [
      [{}, nil, HEIGHT, "absent inside the window"],
      [{}, nil, FAR_PAST, "absent inside the window, height past the ceiling"],
      [{ sig => PROCESSED }, nil, FAR_PAST, "seen at processed, no error"],
      [{ sig => FAILED_PROCESSED }, nil, FAR_PAST, "an ERROR seen only at processed (the regression)"],
      [{ sig => { "err" => ERR } }, nil, FAR_PAST, "an error with no commitment at all"],
      [{}, Net::ReadTimeout.new("t"), FAR_PAST, "status read timed out"],
      [{}, Solana::Client::RpcError.new("HTTP 503"), FAR_PAST, "status read 503"]
    ]
    could_still_land.each do |statuses, raises, height, label|
      prepare(ramp, vault: vault, statuses: statuses, status_raises: raises, height: height)
      assert_not_equal 200, response.status, "prepare built a second transfer: #{label}"
      cosign(ramp, vault: vault, statuses: statuses, status_raises: raises, height: height)
      assert_not_equal 200, response.status, "cosign signed a second transfer: #{label}"
      assert_one_send_only(ramp, vault, sig, label)
    end
  end

  test "past the five-minute floor, silence is still not death until the chain is past the last valid height" do
    ramp = create_ramp(cashout_deadline_at: 29.minutes.from_now)
    vault = FakeVault.new
    sig = first_send(ramp, vault)
    ceiling = ramp.last_valid_block_height

    travel 10.minutes do
      past_floor = [
        [{}, nil, nil, "absent, block height unreadable"],
        [{}, nil, ceiling - 1, "absent, height below the last valid height"],
        [{}, nil, ceiling, "absent, height AT the last valid height"],
        [{ sig => FAILED_PROCESSED }, nil, FAR_PAST, "an error at processed, height far past"],
        [{ sig => PROCESSED }, nil, FAR_PAST, "seen at processed, height far past"],
        [{}, Net::ReadTimeout.new("t"), FAR_PAST, "status read failed, height far past"]
      ]
      past_floor.each do |statuses, raises, height, label|
        prepare(ramp, vault: vault, statuses: statuses, status_raises: raises, height: height)
        assert_not_equal 200, response.status, "prepare built a second transfer: #{label}"
        cosign(ramp, vault: vault, statuses: statuses, status_raises: raises, height: height)
        assert_not_equal 200, response.status, "cosign signed a second transfer: #{label}"
        assert_one_send_only(ramp, vault, sig, label)
      end

      # The landing appears only on the SECOND status read, the one made after
      # the finalized height: the height does not overrule it.
      late = { sig => ->(read) { read >= 2 ? FINAL : nil } }
      prepare(ramp, vault: vault, statuses: late, height: FAR_PAST)
      assert_response :unprocessable_entity
      assert_match(/already sent/, JSON.parse(response.body)["error"])
      cosign(ramp, vault: vault, statuses: late, height: FAR_PAST)
      assert_response :unprocessable_entity
      assert_one_send_only(ramp, vault, sig, "landed between the two status reads")

      # Now the chain says so: absent, and the finalized height is past it.
      prepare(ramp, vault: vault, height: ceiling + 1)
      assert_response :success, response.body
      cosign(ramp, vault: vault, height: ceiling + 1)
      assert_response :success, response.body
      assert_equal 2, vault.offramp_cosign_calls.size
      assert_equal 0, ramp.reload.failed_send_count, "a send that never executed is not counted"
    end
  end

  test "a landed send shuts both doors for good" do
    ramp = create_ramp
    vault = FakeVault.new
    sig = first_send(ramp, vault)

    [LANDED, FINAL].each do |status|
      prepare(ramp, vault: vault, statuses: { sig => status }, height: FAR_PAST)
      assert_response :unprocessable_entity
      cosign(ramp, vault: vault, statuses: { sig => status }, height: FAR_PAST)
      assert_response :unprocessable_entity
    end
    assert_one_send_only(ramp, vault, sig, "landed")
  end

  test "an error at a confirmed or finalized block is final: the retry is built, counted and signed once" do
    [FAILED, FAILED_FINAL].each do |status|
      ramp = create_ramp
      vault = FakeVault.new
      sig = first_send(ramp, vault)

      prepare(ramp, vault: vault, statuses: { sig => status })
      assert_response :success, response.body
      cosign(ramp, vault: vault, statuses: { sig => status })
      assert_response :success, response.body

      assert_equal 2, vault.offramp_cosign_calls.size
      assert_equal 1, ramp.reload.failed_send_count, "the house-paid failure is counted once"
    end
  end

  # THE VERDICT CARRIES THE STATUS IT WAS JUDGED ON. The first status read is
  # absent, the finalized height is past the ceiling, and the SECOND read
  # shows the send failed at finalized. Cosign used to read the error off the
  # first (nil) status: the player got a 422 carrying a raw NoMethodError and
  # the re-arm rolled back. (The reviewer's probe.)
  test "a failure seen only on the second status read re-arms and counts once, with the chain's own error" do
    ramp = create_ramp(cashout_deadline_at: 29.minutes.from_now)
    vault = FakeVault.new
    sig = first_send(ramp, vault)
    first_broadcast_at = ramp.broadcast_at

    travel 10.minutes do
      late_failure = { sig => ->(read) { read >= 2 ? FAILED_FINAL : nil } }
      logged = nil
      capture = lambda do |error, **|
        logged = error.message
        nil
      end
      ErrorLog.stub :capture!, capture do
        cosign(ramp, vault: vault, statuses: late_failure, height: FAR_PAST)
      end

      assert_response :success, response.body
      assert_no_match(/undefined method/, response.body)
      ramp.reload
      assert ramp.sending?, "re-armed and claimed again by this cosign"
      # The fake vault signs every wire with one canned signature, so the new
      # claim shows in its broadcast anchor, not in the signature.
      assert_operator ramp.broadcast_at, :>, first_broadcast_at + 9.minutes, "a fresh claim, with a fresh anchor"
      assert_equal 1, ramp.failed_send_count, "the house-paid failure is counted once"
      assert_equal 2, vault.offramp_cosign_calls.size
      assert_match(/#{Regexp.escape(sig)}/, logged.to_s)
      assert_match(/InstructionError/, logged.to_s, "the logged error is the judged status's, not nil")
    end
  end

  test "prepare on a sending row writes no send state: a prepared retry that is never cosigned changes nothing" do
    ramp = create_ramp
    vault = FakeVault.new
    sig = first_send(ramp, vault)
    at = ramp.broadcast_at
    ceiling = ramp.last_valid_block_height

    prepare(ramp, vault: vault, statuses: { sig => FAILED })
    assert_response :success, response.body
    ramp.reload
    assert ramp.sending?
    assert_equal sig, ramp.sent_signature
    assert_equal at, ramp.broadcast_at
    assert_equal ceiling, ramp.last_valid_block_height
    assert_equal 0, ramp.failed_send_count
    assert_equal 1, vault.offramp_cosign_calls.size, "prepare alone house-signed something"

    # The chain then says the first landed after all (the prepare read was on
    # another answer): cosign still refuses, because it reads again itself.
    cosign(ramp, vault: vault, statuses: { sig => LANDED })
    assert_response :unprocessable_entity
    assert_equal 1, vault.offramp_cosign_calls.size
  end

  test "the failed-send cap still ends the row, reached through the page's prepare then cosign" do
    ramp = create_ramp
    vault = FakeVault.new
    first_send(ramp, vault)

    10.times do
      break unless ramp.reload.sending?

      dead = { ramp.sent_signature => FAILED }
      prepare(ramp, vault: vault, statuses: dead)
      cosign(ramp, vault: vault, statuses: dead)
    end

    ramp.reload
    assert ramp.failed?, "the cap never ended the row"
    assert_equal CdpRampTransaction::MAX_FAILED_SENDS, ramp.failed_send_count
    assert_equal CdpRampTransaction::MAX_FAILED_SENDS, vault.offramp_cosign_calls.size,
                 "the house signs the first send and one for each re-arm below the cap, and no more"
  end
end

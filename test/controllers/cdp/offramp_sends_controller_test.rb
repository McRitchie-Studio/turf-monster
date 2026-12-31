require "test_helper"

class Cdp::OfframpSendsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @user = users(:jordan)
    # The off-ramp sends FROM a custodial wallet, so this user needs one.
    # generate_managed_wallet! alone no longer provides it — web3-only onboarding
    # (default ON since 2026-08-15) makes it a no-op.
    grant_managed_wallet!(@user)
    @to_address = Solana::Keypair.generate.address
  end

  def with_cdp_ramp(value = "true")
    original = ENV["ENABLE_CDP_RAMP"]
    value.nil? ? ENV.delete("ENABLE_CDP_RAMP") : ENV["ENABLE_CDP_RAMP"] = value
    yield
  ensure
    original.nil? ? ENV.delete("ENABLE_CDP_RAMP") : ENV["ENABLE_CDP_RAMP"] = original
  end

  def create_ramp(user: @user, wallet_mode: "web2", wallet_address: nil, **attrs)
    CdpRampTransaction.create!({
      user: user,
      direction: "offramp",
      wallet_address: wallet_address || (wallet_mode == "web2" ? user.web2_solana_address : Solana::Keypair.generate.address),
      wallet_mode: wallet_mode,
      status: "cdp_created",
      to_address: @to_address,
      sell_amount_value: BigDecimal("19"),
      sell_amount_currency: "USDC",
      cashout_deadline_at: 25.minutes.from_now
    }.merge(attrs))
  end

  # Full get_account_info envelope (FakeSolanaClient returns account_infos
  # values verbatim, mirroring the real RPC's { "value" => ... } shape).
  def token_account_info
    mint_bytes = Solana::Keypair.decode_base58(Solana::Config::USDC_MINT)
    { "value" => {
      "owner" => Cdp::OfframpDestination::TOKEN_PROGRAM_ID_B58,
      "data" => [Base64.strict_encode64(mint_bytes + ("\x00" * 133).b), "base64"]
    } }
  end

  # NB: FakeSolanaClient defines #call (the raw JSON-RPC passthrough), and
  # Minitest's stub INVOKES a callable value — wrap in a lambda so the stub
  # returns the fake instead of calling it.
  def stub_solana_client(fake_client, &block)
    Solana::Client.stub :new, ->(*) { fake_client }, &block
  end

  # ── Gates shared by all three endpoints ────────────────────────────────────

  test "404s when the flag is off" do
    with_cdp_ramp(nil) do
      post cdp_offramp_confirm_send_path, params: { partner_user_ref: "tm-x" }, as: :json
      assert_response :not_found
    end
  end

  test "requires authentication (JSON 401)" do
    with_cdp_ramp do
      post cdp_offramp_confirm_send_path, params: { partner_user_ref: "tm-x" }, as: :json
      assert_response :unauthorized
    end
  end

  test "404s another user's ramp and unknown refs" do
    with_cdp_ramp do
      other = create_ramp(user: users(:sam), wallet_mode: "web3")
      log_in_as @user

      post cdp_offramp_confirm_send_path, params: { partner_user_ref: other.partner_user_ref }, as: :json
      assert_response :not_found

      post cdp_offramp_confirm_send_path, params: { partner_user_ref: "tm-nope" }, as: :json
      assert_response :not_found
    end
  end

  # ── confirm_send (managed) ─────────────────────────────────────────────────

  test "confirm_send stamps confirmed_at and enqueues the send job" do
    with_cdp_ramp do
      ramp = create_ramp
      log_in_as @user

      post cdp_offramp_confirm_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
      assert_response :success

      ramp.reload
      assert ramp.confirmed_at.present?, "confirm_send must stamp the fresh confirmation"
      job = enqueued_jobs.find { |j| j[:job] == Cdp::OfframpSendJob }
      assert job, "expected Cdp::OfframpSendJob to be enqueued"
      assert_equal ramp.id, job[:args].first["ramp_id"]
    end
  end

  test "confirm_send rejects a Phantom-mode ramp" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      post cdp_offramp_confirm_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
      assert_response :unprocessable_entity
      assert_empty enqueued_jobs.select { |j| j[:job] == Cdp::OfframpSendJob }
    end
  end

  test "confirm_send rejects rows that aren't cdp_created or are past the window" do
    with_cdp_ramp do
      log_in_as @user

      early = create_ramp(status: "returned", cashout_deadline_at: nil)
      post cdp_offramp_confirm_send_path, params: { partner_user_ref: early.partner_user_ref }, as: :json
      assert_response :unprocessable_entity

      late = create_ramp(cashout_deadline_at: 2.minutes.from_now)
      post cdp_offramp_confirm_send_path, params: { partner_user_ref: late.partner_user_ref }, as: :json
      assert_response :unprocessable_entity
      assert_nil late.reload.confirmed_at

      assert_empty enqueued_jobs.select { |j| j[:job] == Cdp::OfframpSendJob }
    end
  end

  test "confirm_send is idempotent for an in-flight send (no duplicate job)" do
    with_cdp_ramp do
      ramp = create_ramp(status: "sending", sent_signature: "SigX")
      log_in_as @user

      post cdp_offramp_confirm_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
      assert_response :success
      assert_equal "sending", JSON.parse(response.body)["status"]
      assert_empty enqueued_jobs.select { |j| j[:job] == Cdp::OfframpSendJob }
    end
  end

  # ── prepare_send (Phantom) ─────────────────────────────────────────────────

  test "prepare_send resolves the destination, builds the unsigned tx, and stamps confirmed_at" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      fake_client = FakeSolanaClient.new({}, account_infos: { @to_address => token_account_info })
      vault = FakeVault.new
      stub_solana_client(fake_client) do
        Solana::Vault.stub :new, vault do
          post cdp_offramp_prepare_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
        end
      end

      assert_response :success
      body = JSON.parse(response.body)
      assert body["serialized_tx"].present?
      assert_equal ramp.wallet_address, body["wallet_address"]
      assert_equal @to_address, body["destination_token_account"]
      assert_equal 19_000_000, body["amount_base_units"]
      assert ramp.reload.confirmed_at.present?

      build = vault.offramp_unsigned_calls.first
      assert_equal ramp.wallet_address, build[:wallet]
      assert_equal 19_000_000, build[:amount]
    end
  end

  test "prepare_send fails closed when the destination can't be resolved" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      fake_client = FakeSolanaClient.new({}) # nothing on-chain
      stub_solana_client(fake_client) do
        post cdp_offramp_prepare_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
      end

      assert_response :unprocessable_entity
      assert_match(/paused for safety/, JSON.parse(response.body)["error"])
    end
  end

  test "prepare_send rejects managed-mode ramps" do
    with_cdp_ramp do
      ramp = create_ramp # web2
      log_in_as @user

      post cdp_offramp_prepare_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
      assert_response :unprocessable_entity
    end
  end

  # ── sent (Phantom signature report) ────────────────────────────────────────

  test "sent verifies the signature on-chain, records it, and nudges the poll" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      # MockTxSignature… routes through the test stub in
      # config/initializers/test_solana_stubs.rb (permissive verified shape).
      post cdp_offramp_sent_path,
           params: { partner_user_ref: ramp.partner_user_ref, tx_signature: "MockTxSignature_offramp_1" },
           as: :json

      assert_response :success
      ramp.reload
      assert ramp.sent?
      assert_equal "MockTxSignature_offramp_1", ramp.sent_signature
      assert enqueued_jobs.any? { |j| j[:job] == Cdp::OfframpPollJob }, "poll reconciliation re-scheduled"
    end
  end

  test "sent rejects a blank signature and a mismatched re-report" do
    with_cdp_ramp do
      log_in_as @user

      ramp = create_ramp(wallet_mode: "web3")
      post cdp_offramp_sent_path, params: { partner_user_ref: ramp.partner_user_ref, tx_signature: "" }, as: :json
      assert_response :unprocessable_entity

      recorded = create_ramp(wallet_mode: "web3", status: "sent", sent_signature: "MockTxSignature_old")
      post cdp_offramp_sent_path,
           params: { partner_user_ref: recorded.partner_user_ref, tx_signature: "MockTxSignature_new" },
           as: :json
      assert_response :unprocessable_entity
      assert_equal "MockTxSignature_old", recorded.reload.sent_signature
    end
  end

  test "sent rejects a signature that can't be verified on-chain" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      fake_client = FakeSolanaClient.new({}) # get_transaction → nil (not found)
      stub_solana_client(fake_client) do
        post cdp_offramp_sent_path,
             params: { partner_user_ref: ramp.partner_user_ref, tx_signature: "UnknownSig111" },
             as: :json
      end

      assert_response :unprocessable_entity
      ramp.reload
      assert ramp.cdp_created?, "an unverified signature must not advance the row"
      assert_nil ramp.sent_signature
    end
  end

  test "sent rejects a confirmed tx that was NOT signed by the ramp's wallet" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      foreign_tx = {
        "meta" => { "err" => nil },
        "transaction" => {
          "message" => {
            "header" => { "numRequiredSignatures" => 1 },
            "accountKeys" => [Solana::Keypair.generate.address, ramp.wallet_address]
          }
        }
      }
      fake_client = FakeSolanaClient.new({}, transactions: { "ForeignSig111" => foreign_tx })
      stub_solana_client(fake_client) do
        post cdp_offramp_sent_path,
             params: { partner_user_ref: ramp.partner_user_ref, tx_signature: "ForeignSig111" },
             as: :json
      end

      assert_response :unprocessable_entity
      assert_match(/not signed by/, JSON.parse(response.body)["error"])
      assert ramp.reload.cdp_created?
    end
  end

  test "sent rejects managed-mode ramps (server owns that send)" do
    with_cdp_ramp do
      ramp = create_ramp # web2
      log_in_as @user

      post cdp_offramp_sent_path,
           params: { partner_user_ref: ramp.partner_user_ref, tx_signature: "MockTxSignature_x" },
           as: :json
      assert_response :unprocessable_entity
    end
  end

  # ── cosign_send (Phantom, house pays the fee) ──────────────────────────────
  #
  # phantom-cashout-needs-sol: the cash-out wire names the HOUSE as fee payer,
  # so Phantom's signature alone does not make it broadcastable. These pin the
  # hop that fills the admin slot — and the guard that keeps the house's
  # signature from being spent on anything but this cash-out.

  test "cosign_send validates against the server's OWN destination and amount, then cosigns" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      fake_client = FakeSolanaClient.new({}, account_infos: { @to_address => token_account_info })
      vault = FakeVault.new
      stub_solana_client(fake_client) do
        Solana::Vault.stub :new, vault do
          post cdp_offramp_cosign_send_path,
               params: { partner_user_ref: ramp.partner_user_ref, signed_tx: "PHANTOM_SIGNED_WIRE" },
               as: :json
        end
      end

      assert_response :success
      body = JSON.parse(response.body)
      assert_equal "FakeOfframpSendSig", body["tx_signature"]
      assert_equal "pending", body["state"]
      refute body.key?("signed_tx"), "the browser is handed the signature, never bytes it would have to broadcast"
      assert_equal ["COSIGNED_PHANTOM_SIGNED_WIRE"], vault.client.sent_transactions,
                   "the SERVER broadcasts the house-signed wire, once"

      # THE EXPECTATION IS BUILT FROM THE SERVER'S OWN STATE AND TAKES NO WIRE.
      # That is the point of the shape: the server states the cash-out from the
      # ramp row, and the client's bytes are only ever the thing JUDGED against
      # it. The wire reaches the cosign, one step later.
      assert_equal ["PHANTOM_SIGNED_WIRE"], vault.offramp_cosign_calls,
                   "the client's wire is judged, never used to build the expectation"

      guard = vault.offramp_cosign_guard_calls.first
      refute guard.key?(:wire), "a rebuilt expectation must not be derived from anything the client sent"
      assert_equal ramp.wallet_address, guard[:wallet]
      assert_equal @to_address, guard[:destination],
                   "the destination is re-resolved server-side, never read off the request"
      assert_equal 19_000_000, guard[:amount],
                   "the amount comes from the ramp row, never from the client"

      ramp.reload
      assert ramp.sending?, "the row leaves cdp_created once the house returns a signed wire (one cosign per row)"
      assert_equal "FakeOfframpSendSig", ramp.sent_signature,
                   "the signature is persisted BEFORE the signed bytes leave the server"
    end
  end

  test "cosign_send refuses a wire the guard rejects, and says nothing about why" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      fake_client = FakeSolanaClient.new({}, account_infos: { @to_address => token_account_info })
      vault = FakeVault.new
      vault.offramp_cosign_raises = "token_accounts_mismatch: ix 0 accounts=attacker..."
      stub_solana_client(fake_client) do
        Solana::Vault.stub :new, vault do
          post cdp_offramp_cosign_send_path,
               params: { partner_user_ref: ramp.partner_user_ref, signed_tx: "TAMPERED" },
               as: :json
        end
      end

      assert_response :unprocessable_entity
      error = JSON.parse(response.body)["error"]
      assert_match(/didn't match your cash-out/, error)
      assert_no_match(/token_accounts_mismatch/, error,
                      "the guard's forensic reason is logged server-side, never returned")
      assert_empty vault.offramp_cosign_calls, "validate-then-cosign: nothing is signed on reject"
      assert_empty vault.offramp_preflight_calls, "a wire the guard refuses is never simulated"
      assert ramp.reload.cdp_created?, "a rejected wire must not advance the row"
    end
  end

  # THE REWIND RULE. Every test below drives Cdp::OfframpSendsController#cosign
  # against a row already :sending, because that is where a wrong answer builds
  # a SECOND full-amount transfer and sends the player's USDC twice. The status
  # map is FakeSolanaClient's first positional argument — it answers
  # confirm_transaction (getSignatureStatuses WITH searchTransactionHistory),
  # which is the lookup that can tell an unindexed send from a dead one.

  #
  # `block_height` is what getBlockHeight answers, at every commitment. Left
  # nil the read FAILS, as it does on a dead node, so a test that seeds no
  # height can never be told a send is dead. CEILING is the last valid height
  # a row under test is created with.
  CEILING = 1_000
  PAST_CEILING = CEILING + 1
  PAST_FLOOR = CdpRampTransaction::BLOCKHASH_LAPSE + 1.minute

  def cosign_post(ramp, vault:, statuses: {}, signed_tx: "PHANTOM_SIGNED_WIRE", block_height: nil, status_raises: nil)
    fake_client = FakeSolanaClient.new(statuses, account_infos: { @to_address => token_account_info },
                                                 block_height: block_height, status_raises: status_raises)
    stub_solana_client(fake_client) do
      Solana::Vault.stub :new, vault do
        post cdp_offramp_cosign_send_path,
             params: { partner_user_ref: ramp.partner_user_ref, signed_tx: signed_tx },
             as: :json
      end
    end
  end

  test "cosign_send REFUSES while the recorded send is still unconfirmed — never a second wire" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "InFlight111",
                         broadcast_at: 30.seconds.ago)
      log_in_as @user

      vault = FakeVault.new
      # No status for the signature: absent from a history-searched lookup.
      # THIRTY SECONDS after broadcast that means in-flight or unindexed, NOT
      # dead — this is the double-send the review caught.
      cosign_post(ramp, vault: vault, statuses: {})

      assert_response :unprocessable_entity
      assert_match(/still being confirmed/, JSON.parse(response.body)["error"])
      assert_empty vault.offramp_cosign_calls,
                   "an ambiguous send must NEVER be rewound: the first transfer may still land, and " \
                   "a second signed wire would send the player's USDC twice"
      assert_empty vault.offramp_preflight_calls, "a refused row spends no simulation"
      ramp.reload
      assert ramp.sending?, "the row is left exactly as it was"
      assert_equal "InFlight111", ramp.sent_signature, "the recorded signature must survive"
    end
  end

  test "cosign_send re-arms once the chain is past the send's last valid block height with the send absent" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "NeverLanded111",
                         broadcast_at: PAST_FLOOR.ago, last_valid_block_height: CEILING)
      log_in_as @user

      vault = FakeVault.new
      cosign_post(ramp, vault: vault, statuses: {}, block_height: PAST_CEILING)

      assert_response :success
      assert_equal ["PHANTOM_SIGNED_WIRE"], vault.offramp_cosign_calls
      ramp.reload
      assert ramp.sending?
      assert_equal "FakeOfframpSendSig", ramp.sent_signature, "the dead signature is replaced"
      expected = PAST_CEILING + OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS + OnchainSendVerdict::BLOCKHASH_CEILING_MARGIN
      assert_equal expected, ramp.last_valid_block_height, "the new send records its own ceiling, not the dead one's"
    end
  end

  test "cosign_send does NOT re-arm on the wall clock: past five minutes with the height unread or not yet past" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "Silent111",
                         broadcast_at: 1.hour.ago, last_valid_block_height: CEILING)
      log_in_as @user
      vault = FakeVault.new

      [nil, CEILING - 1, CEILING].each do |height|
        cosign_post(ramp, vault: vault, statuses: {}, block_height: height)

        assert_response :unprocessable_entity, "block height #{height.inspect}"
        assert_match(/still being confirmed/, JSON.parse(response.body)["error"])
        assert_empty vault.offramp_cosign_calls,
                     "block height #{height.inspect}: silence on a slow or halted cluster is not a dead blockhash"
        assert_equal "Silent111", ramp.reload.sent_signature
      end
    end
  end

  test "cosign_send re-arms on a DEFINITIVE on-chain failure without waiting out the window" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "Failed111",
                         broadcast_at: 10.seconds.ago)
      log_in_as @user

      vault = FakeVault.new
      cosign_post(ramp, vault: vault, statuses: { "Failed111" => failed_status })

      assert_response :success
      assert_equal ["PHANTOM_SIGNED_WIRE"], vault.offramp_cosign_calls,
                   "an err at a confirmed block proves the funds did not move, so a fresh attempt is safe immediately"
    end
  end

  test "REGRESSION: an error seen only at processed re-arms nothing, on either door" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "Forked111",
                         broadcast_at: 1.hour.ago, last_valid_block_height: CEILING)
      log_in_as @user
      vault = FakeVault.new
      forked = { "Forked111" => failed_status.merge("confirmationStatus" => "processed") }

      # Every aid to a wrong answer is present: an old broadcast and a height
      # past the ceiling. The error is still not final.
      prepare_post(ramp, vault: vault, statuses: forked, block_height: PAST_CEILING)
      assert_response :unprocessable_entity
      assert_match(/still being confirmed/, JSON.parse(response.body)["error"])

      cosign_post(ramp, vault: vault, statuses: forked, block_height: PAST_CEILING)
      assert_response :unprocessable_entity
      assert_match(/still being confirmed/, JSON.parse(response.body)["error"])

      assert_empty vault.offramp_unsigned_calls, "a second transfer was built on an error that is not final"
      assert_empty vault.offramp_cosign_calls, "the house signed a second transfer on an error that is not final"
      ramp.reload
      assert ramp.sending?
      assert_equal "Forked111", ramp.sent_signature
      assert_equal 0, ramp.failed_send_count

      status_post(ramp, statuses: forked, block_height: PAST_CEILING)
      assert_equal "pending", JSON.parse(response.body)["state"], "the page is offered no retry"
    end
  end

  test "cosign_send refuses a SECOND cosign once the first send landed on-chain" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "LandedSig111",
                         broadcast_at: 1.minute.ago)
      log_in_as @user

      vault = FakeVault.new
      cosign_post(ramp, vault: vault,
                  statuses: { "LandedSig111" => { "err" => nil, "confirmationStatus" => "confirmed" } })

      assert_response :unprocessable_entity
      assert_match(/already sent/, JSON.parse(response.body)["error"])
      assert_empty vault.offramp_cosign_calls,
                   "the house must not fund a second transfer for a cash-out that already sent"
      assert_equal "LandedSig111", ramp.reload.sent_signature
    end
  end

  test "cosign_send renders NO wire when the row claim fails" do
    with_cdp_ramp do
      # A row stuck :sending with no signature: the rewind path has nothing to
      # verify, so it proceeds — and mark_sending! then refuses the claim
      # because the row is not :cdp_created.
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: nil)
      log_in_as @user

      vault = FakeVault.new
      cosign_post(ramp, vault: vault)

      assert_response :unprocessable_entity
      body = JSON.parse(response.body)
      assert_nil body["signed_tx"],
                 "a wire handed out is a wire that can be BROADCAST — when the claim fails the cap " \
                 "is only real if the bytes are withheld"
      assert_match(/already being sent/, body["error"])
      assert_nil ramp.reload.sent_signature
      assert_empty vault.client.sent_transactions, "and nothing is broadcast for a claim that was lost"
    end
  end

  # ── The pre-flight (simulate-cashout-before-cosign-return) ─────────────────
  #
  # The browser broadcasts the cosigned wire with skipPreflight:true, and a wire
  # that fails on chain still charges its fee payer — the house. So the server
  # simulates the cosigned bytes BEFORE it claims the row and BEFORE the bytes
  # leave, and a failed simulation returns nothing and claims nothing.

  test "cosign_send simulates the house-cosigned wire before claiming the row and returning it" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      row_at_simulation = nil
      vault = FakeVault.new
      vault.offramp_preflight_probe = lambda do |_wire|
        fresh = CdpRampTransaction.find(ramp.id)
        row_at_simulation = { status: fresh.status, sent_signature: fresh.sent_signature }
      end
      cosign_post(ramp, vault: vault)

      assert_response :success
      assert_equal ["COSIGNED_PHANTOM_SIGNED_WIRE"], vault.client.sent_transactions
      assert_equal ["COSIGNED_PHANTOM_SIGNED_WIRE"], vault.offramp_preflight_calls,
                   "the simulation runs on the exact house-signed bytes that are broadcast"
      assert_equal({ status: "cdp_created", sent_signature: nil }, row_at_simulation,
                   "the claim is taken only AFTER the simulation passes, so a failed or interrupted " \
                   "simulation can never leave a row claiming a signature that was not returned")
      ramp.reload
      assert ramp.sending?
      assert_equal "FakeOfframpSendSig", ramp.sent_signature
    end
  end

  test "cosign_send withholds the signed wire when the simulation fails, and claims nothing" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      vault = FakeVault.new
      vault.offramp_preflight_raises =
        "Pre-flight simulation failed: {\"InstructionError\"=>[2, {\"Custom\"=>1}]}\nProgram log: Error: insufficient funds"

      assert_difference -> { ErrorLog.where(target: ramp).count }, 1 do
        cosign_post(ramp, vault: vault)
      end

      assert_response :unprocessable_entity
      body = JSON.parse(response.body)
      assert_nil body["signed_tx"], "a wire the chain would refuse must never reach the browser"
      assert_nil body["tx_signature"]
      assert_match(/couldn't confirm this cash-out would go through/, body["error"])
      assert_no_match(/InstructionError|insufficient funds|Program log/, body["error"],
                      "the simulation's detail is logged server-side, never returned")
      assert_equal ["PHANTOM_SIGNED_WIRE"], vault.offramp_cosign_calls
      assert_equal ["COSIGNED_PHANTOM_SIGNED_WIRE"], vault.offramp_preflight_calls

      ramp.reload
      assert ramp.cdp_created?, "a refused simulation must not advance the row"
      assert_nil ramp.sent_signature, "no row may claim a signature that was never returned"
      assert_nil ramp.broadcast_at
    end
  end

  test "a retry after a failed simulation cosigns again — the row was never capped" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      refusing = FakeVault.new
      refusing.offramp_preflight_raises = "Pre-flight simulation failed: blocked"
      cosign_post(ramp, vault: refusing)
      assert_response :unprocessable_entity

      cosign_post(ramp, vault: FakeVault.new)

      assert_response :success
      assert_equal "FakeOfframpSendSig", JSON.parse(response.body)["tx_signature"]
      assert ramp.reload.sending?
    end
  end

  test "a failed simulation after a verified-dead re-arm leaves the row re-armed, never claiming" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "Failed111",
                         broadcast_at: 10.seconds.ago)
      log_in_as @user

      vault = FakeVault.new
      vault.offramp_preflight_raises = "Pre-flight simulation failed: blocked"
      cosign_post(ramp, vault: vault, statuses: { "Failed111" => failed_status })

      assert_response :unprocessable_entity
      assert_nil JSON.parse(response.body)["signed_tx"]
      ramp.reload
      assert ramp.cdp_created?,
             "the dead send was proven dead on chain, so its re-arm stands; the fresh wire failed, so it claims nothing"
      assert_nil ramp.sent_signature
      assert_nil ramp.broadcast_at
    end
  end

  test "a simulation that could not give a verdict tells the player to try again, not to check their wallet" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      vault = FakeVault.new
      vault.offramp_preflight_unavailable = "Pre-flight simulation could not be run: Network error: execution expired"

      assert_difference -> { ErrorLog.where(target: ramp).count }, 1 do
        cosign_post(ramp, vault: vault)
      end

      assert_response :bad_gateway
      body = JSON.parse(response.body)
      assert_nil body["signed_tx"]
      assert_match(/Solana is busy right now/, body["error"])
      assert_no_match(/wallet|USDC|start the cash-out again/i, body["error"],
                      "an outage says nothing about the player's wallet, so it must not send them to check it")
      assert_no_match(/execution expired/, body["error"])
      assert ramp.reload.cdp_created?, "an unrunnable simulation claims nothing"
    end
  end

  test "a failed simulation and an unrunnable one give the player different messages" do
    with_cdp_ramp do
      log_in_as @user

      refused = FakeVault.new
      refused.offramp_preflight_raises = "Pre-flight simulation failed: blocked"
      cosign_post(create_ramp(wallet_mode: "web3"), vault: refused)
      refused_status = response.status
      refused_error = JSON.parse(response.body)["error"]

      unrunnable = FakeVault.new
      unrunnable.offramp_preflight_unavailable = "Pre-flight simulation returned no result"
      cosign_post(create_ramp(wallet_mode: "web3"), vault: unrunnable)
      unrunnable_error = JSON.parse(response.body)["error"]

      assert_equal 422, refused_status
      assert_match(/Check that your wallet still holds the USDC/, refused_error)
      assert_response :bad_gateway
      assert_not_equal refused_error, unrunnable_error
    end
  end

  # ── THE FAILED-SEND CAP (cap-cashout-failed-send-rearms) ───────────────────
  #
  # The house is the fee payer, and a wire that EXECUTES and fails still charges
  # it. A player can add a Lighthouse clock assertion that passes the pre-flight
  # and fails on landing; every :failed verdict used to re-arm the row for
  # another house-signed wire with no count. These drive the loop end to end
  # through the endpoint: each round, the previously claimed signature reads
  # :failed on chain and the player asks for another cosign.

  def failed_status
    { "err" => { "InstructionError" => [0, { "Custom" => 6001 }] }, "confirmationStatus" => "confirmed" }
  end

  test "cosign_send re-arms every failed send below the cap and counts each one" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "Failed0",
                         broadcast_at: 10.seconds.ago)
      log_in_as @user

      (CdpRampTransaction::MAX_FAILED_SENDS - 1).times do |i|
        vault = FakeVault.new
        vault.offramp_send_signature = "Failed#{i + 1}"
        cosign_post(ramp, vault: vault, statuses: { "Failed#{i}" => failed_status })

        assert_response :success, "failed send #{i + 1} of #{CdpRampTransaction::MAX_FAILED_SENDS} must still re-arm"
        assert_equal ["PHANTOM_SIGNED_WIRE"], vault.offramp_cosign_calls
        ramp.reload
        assert ramp.sending?
        assert_equal "Failed#{i + 1}", ramp.sent_signature
        assert_equal i + 1, ramp.failed_send_count
      end
    end
  end

  test "cosign_send refuses the failed send that reaches the cap, ends the row failed, and signs nothing" do
    with_cdp_ramp do
      last = CdpRampTransaction::MAX_FAILED_SENDS - 1
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "FailedLast",
                         broadcast_at: 10.seconds.ago, failed_send_count: last)
      log_in_as @user

      vault = FakeVault.new
      cosign_post(ramp, vault: vault, statuses: { "FailedLast" => failed_status })

      assert_response :unprocessable_entity
      body = JSON.parse(response.body)
      assert_nil body["signed_tx"], "no further house-signed wire may leave for this row"
      assert_match(/start a new cash-out/i, body["error"])
      assert_empty vault.offramp_cosign_calls, "the house signs nothing once the row is capped"
      assert_empty vault.offramp_preflight_calls, "a capped row spends no simulation"
      assert_empty vault.offramp_cosign_guard_calls

      ramp.reload
      assert ramp.failed?
      assert_equal CdpRampTransaction::MAX_FAILED_SENDS, ramp.failed_send_count
    end
  end

  test "a capped row keeps refusing, with the same start-over copy, on every send endpoint" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "failed", sent_signature: "FailedLast",
                         failed_send_count: CdpRampTransaction::MAX_FAILED_SENDS)
      log_in_as @user

      vault = FakeVault.new
      cosign_post(ramp, vault: vault)
      assert_response :unprocessable_entity
      assert_match(/start a new cash-out/i, JSON.parse(response.body)["error"])
      assert_empty vault.offramp_cosign_calls

      stub_solana_client(FakeSolanaClient.new({}, account_infos: { @to_address => token_account_info })) do
        Solana::Vault.stub :new, vault do
          post cdp_offramp_prepare_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
        end
      end
      assert_response :unprocessable_entity
      assert_match(/start a new cash-out/i, JSON.parse(response.body)["error"])
      assert_empty vault.offramp_unsigned_calls
    end
  end

  test "each failed-send re-arm writes a durable ErrorLog on the row, and so does the cap" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "Failed0",
                         broadcast_at: 10.seconds.ago)
      log_in_as @user

      assert_difference -> { ErrorLog.where(target: ramp).count }, 1 do
        cosign_post(ramp, vault: FakeVault.new, statuses: { "Failed0" => failed_status })
      end
      assert_response :success
      rearm_log = ErrorLog.where(target: ramp).order(:id).last
      assert_match(/Failed0/, rearm_log.message, "the log names the dead signature the house paid for")
      assert_match(%r{1 of #{CdpRampTransaction::MAX_FAILED_SENDS}}, rearm_log.message)
      assert_equal @user, rearm_log.parent

      ramp.update!(failed_send_count: CdpRampTransaction::MAX_FAILED_SENDS - 1)
      assert_difference -> { ErrorLog.where(target: ramp).count }, 1 do
        cosign_post(ramp, vault: FakeVault.new, statuses: { "FakeOfframpSendSig" => failed_status })
      end
      assert_match(/cap reached/i, ErrorLog.where(target: ramp).order(:id).last.message)
    end
  end

  test "a never-landed re-arm is not counted against the cap" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "NeverLanded111",
                         broadcast_at: PAST_FLOOR.ago, last_valid_block_height: CEILING,
                         failed_send_count: CdpRampTransaction::MAX_FAILED_SENDS - 1)
      log_in_as @user

      cosign_post(ramp, vault: FakeVault.new, statuses: {}, block_height: PAST_CEILING)

      assert_response :success, "a send that never executed charged the house nothing, so it cannot close the row"
      ramp.reload
      assert ramp.sending?
      assert_equal CdpRampTransaction::MAX_FAILED_SENDS - 1, ramp.failed_send_count
    end
  end

  # The re-arm and its count commit in the same hold as the guard. When the
  # guard then refuses the wire, the whole hold rolls back: nothing re-armed,
  # so nothing is counted, and the row still carries the dead signature.
  test "a failed-send re-arm rolled back by the guard is not counted" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "Failed0",
                         broadcast_at: 10.seconds.ago)
      log_in_as @user

      vault = FakeVault.new
      vault.offramp_cosign_raises = "token_accounts_mismatch"
      cosign_post(ramp, vault: vault, statuses: { "Failed0" => failed_status })

      assert_response :unprocessable_entity
      ramp.reload
      assert ramp.sending?
      assert_equal "Failed0", ramp.sent_signature
      assert_equal 0, ramp.failed_send_count
    end
  end

  test "sent still accepts the wallet now that it sits in signer slot 1 behind the house" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      # The post-fix shape: two signers, house at 0 (fee payer), wallet at 1.
      house_paid = {
        "meta" => { "err" => nil },
        "transaction" => {
          "message" => {
            "header" => { "numRequiredSignatures" => 2 },
            "accountKeys" => [Solana::Keypair.admin.address, ramp.wallet_address]
          }
        }
      }
      fake_client = FakeSolanaClient.new({}, transactions: { "HousePaidSig111" => house_paid })
      stub_solana_client(fake_client) do
        post cdp_offramp_sent_path,
             params: { partner_user_ref: ramp.partner_user_ref, tx_signature: "HousePaidSig111" },
             as: :json
      end

      assert_response :success
      assert ramp.reload.sent?
      assert_equal "HousePaidSig111", ramp.sent_signature
    end
  end

  # ── the $0.99 withdrawal floor ─────────────────────────────────────────────

  test "prepare_send refuses a withdrawal below the $0.99 floor, naming the floor" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", sell_amount_value: BigDecimal("0.40"))
      log_in_as @user

      fake_client = FakeSolanaClient.new({}, account_infos: { @to_address => token_account_info })
      vault = FakeVault.new
      stub_solana_client(fake_client) do
        Solana::Vault.stub :new, vault do
          post cdp_offramp_prepare_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
        end
      end

      assert_response :unprocessable_entity
      body = JSON.parse(response.body)
      assert_match(/Minimum withdrawal is \$0\.99/, body["error"],
                   "someone with $0.40 stuck must read a FLOOR, not a generic validation failure")
      assert_equal "0.99", body["minimum_usd"]
      assert_empty vault.offramp_unsigned_calls, "no transaction is built below the floor"
      assert_nil ramp.reload.confirmed_at, "a refused cash-out is not stamped as confirmed"
    end
  end

  test "confirm_send refuses a managed withdrawal below the $0.99 floor" do
    with_cdp_ramp do
      ramp = create_ramp(sell_amount_value: BigDecimal("0.40")) # web2
      log_in_as @user

      post cdp_offramp_confirm_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json

      assert_response :unprocessable_entity
      assert_match(/Minimum withdrawal is \$0\.99/, JSON.parse(response.body)["error"])
      assert_empty enqueued_jobs.select { |j| j[:job] == Cdp::OfframpSendJob },
                   "the send job is never enqueued for a sub-floor cash-out"
      assert ramp.reload.cdp_created?
    end
  end

  test "a cash-out at exactly $0.99 is above the floor and proceeds" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3", sell_amount_value: BigDecimal("0.99"))
      log_in_as @user

      fake_client = FakeSolanaClient.new({}, account_infos: { @to_address => token_account_info })
      vault = FakeVault.new
      stub_solana_client(fake_client) do
        Solana::Vault.stub :new, vault do
          post cdp_offramp_prepare_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
        end
      end

      assert_response :success
      assert_equal 990_000, vault.offramp_unsigned_calls.first[:amount]
    end
  end
  # ── The server broadcasts and confirms (turf-wallet-flows-server-broadcast) ─
  #
  # The page used to be handed the house-signed bytes and send them itself. On
  # mainnet the endpoint it was given answers 403 to a browser, so a cash-out
  # was signed, house-signed, claimed, and never sent. The server now sends,
  # and the page polls #send_status. These pin the order (claim, then send),
  # that a refused wire is never sent, and the three terminal states.

  test "cosign_send broadcasts nothing when the guard, the simulation or the window refuses" do
    with_cdp_ramp do
      log_in_as @user

      rejecting = FakeVault.new
      rejecting.offramp_cosign_raises = "unexpected_instruction: ix 3 was not built"
      cosign_post(create_ramp(wallet_mode: "web3"), vault: rejecting)
      assert_response :unprocessable_entity
      assert_empty rejecting.client.sent_transactions, "a wire that is not this cash-out is never sent"

      simulating = FakeVault.new
      simulating.offramp_preflight_raises = "Pre-flight simulation failed: blocked"
      cosign_post(create_ramp(wallet_mode: "web3"), vault: simulating)
      assert_response :unprocessable_entity
      assert_empty simulating.client.sent_transactions, "a wire the program would refuse is never sent"

      late = FakeVault.new
      cosign_post(create_ramp(wallet_mode: "web3", cashout_deadline_at: 1.minute.from_now), vault: late)
      assert_response :unprocessable_entity
      assert_empty late.client.sent_transactions
    end
  end

  test "cosign_send claims the row before it sends, so a send is never unrecorded" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      row_at_send = nil
      vault = FakeVault.new
      original = vault.client.method(:send_transaction)
      vault.client.define_singleton_method(:send_transaction) do |wire, **options|
        fresh = CdpRampTransaction.find(ramp.id)
        row_at_send = { status: fresh.status, sent_signature: fresh.sent_signature, anchored: fresh.broadcast_at.present? }
        original.call(wire, **options)
      end
      cosign_post(ramp, vault: vault)

      assert_response :success
      assert_equal({ status: "sending", sent_signature: "FakeOfframpSendSig", anchored: true }, row_at_send)
    end
  end

  test "cosign_send answers pending when the send times out, and keeps the claim" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      vault = FakeVault.new(send_raises: Net::ReadTimeout.new("Net::ReadTimeout with https://rpc.example.test/?api-key=SECRETKEY123"))
      cosign_post(ramp, vault: vault)

      assert_response :success
      body = JSON.parse(response.body)
      assert_equal "pending", body["state"]
      assert_equal "uncertain", body["broadcast"]
      refute_includes response.body, "SECRETKEY123"
      assert ramp.reload.sending?, "the wire may be on its way: the row is never rewound on a send's answer"
      assert_equal "FakeOfframpSendSig", ramp.sent_signature
    end
  end

  test "cosign_send schedules the check that needs no browser" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user

      assert_enqueued_with(job: Cdp::OfframpRelayVerifyJob, args: [{ ramp_id: ramp.id }]) do
        cosign_post(ramp, vault: FakeVault.new)
      end
    end
  end

  def status_post(ramp, statuses: {}, status_raises: nil, block_height: nil)
    fake_client = FakeSolanaClient.new(statuses, status_raises: status_raises, block_height: block_height)
    stub_solana_client(fake_client) do
      post cdp_offramp_send_status_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
    end
    fake_client
  end

  def sending_ramp(broadcast_at: 20.seconds.ago, **attrs)
    create_ramp(wallet_mode: "web3", status: "sending", sent_signature: "RelayedSig111", broadcast_at: broadcast_at, **attrs)
  end

  test "send_status: pending while the send is absent inside its blockhash window" do
    with_cdp_ramp do
      ramp = sending_ramp
      log_in_as @user

      status_post(ramp)

      assert_response :success
      assert_equal "pending", JSON.parse(response.body)["state"]
      assert ramp.reload.sending?
    end
  end

  test "send_status: confirmed records the send and nudges the Coinbase poll" do
    with_cdp_ramp do
      ramp = sending_ramp
      log_in_as @user

      assert_enqueued_with(job: Cdp::OfframpPollJob) do
        status_post(ramp, statuses: { "RelayedSig111" => { "err" => nil, "confirmationStatus" => "confirmed" } })
      end

      body = JSON.parse(response.body)
      assert_equal "confirmed", body["state"]
      assert_equal "RelayedSig111", body["tx_signature"]
      assert ramp.reload.sent?

      client = status_post(ramp)
      assert_equal "confirmed", JSON.parse(response.body)["state"]
      assert_empty client.status_calls, "a recorded send is not asked about again"
    end
  end

  test "send_status: failed is terminal for the page and leaves the row for the counted re-arm" do
    with_cdp_ramp do
      ramp = sending_ramp
      log_in_as @user

      status_post(ramp, statuses: { "RelayedSig111" => failed_status })

      body = JSON.parse(response.body)
      assert_equal "failed", body["state"]
      assert_match(/no USDC was sent/, body["message"])
      ramp.reload
      assert ramp.sending?, "only #cosign rewinds, and it counts the house-paid failure when it does"
      assert_equal 0, ramp.failed_send_count
    end
  end

  test "send_status: expired only once the chain is past the send's last valid block height" do
    with_cdp_ramp do
      ramp = sending_ramp(broadcast_at: 6.minutes.ago, last_valid_block_height: CEILING)
      log_in_as @user

      # Six minutes of silence is not the proof. Height unread, then not past.
      [nil, CEILING].each do |height|
        status_post(ramp, block_height: height)
        assert_equal "pending", JSON.parse(response.body)["state"], "block height #{height.inspect}"
      end

      client = status_post(ramp, block_height: PAST_CEILING)

      assert_equal "expired", JSON.parse(response.body)["state"]
      assert_equal ["finalized"], client.block_height_calls, "the proof is the FINALIZED height"
      assert_equal 2, client.status_calls.size, "the status is read again after the height"
      assert ramp.reload.sending?
    end
  end

  test "send_status: a height past the ceiling inside the five-minute floor is still pending" do
    with_cdp_ramp do
      ramp = sending_ramp(broadcast_at: 2.minutes.ago, last_valid_block_height: CEILING)
      log_in_as @user

      status_post(ramp, block_height: PAST_CEILING)

      assert_equal "pending", JSON.parse(response.body)["state"]
    end
  end

  test "send_status: a send claimed with no ceiling is given one on its first read, and is not expired by it" do
    with_cdp_ramp do
      ramp = sending_ramp(broadcast_at: 1.hour.ago)
      log_in_as @user

      status_post(ramp, block_height: 5_000)

      assert_equal "pending", JSON.parse(response.body)["state"]
      assert_operator ramp.reload.last_valid_block_height, :>, 5_000
    end
  end

  test "send_status: a status read that fails is pending, never expired" do
    with_cdp_ramp do
      ramp = sending_ramp(broadcast_at: 6.minutes.ago)
      log_in_as @user

      status_post(ramp, status_raises: "HTTP 429 from https://rpc.example.test/?api-key=SECRETKEY123")

      assert_response :success
      assert_equal "pending", JSON.parse(response.body)["state"],
                   "an unanswered read past the window would otherwise read as 'never landed'"
      refute_includes response.body, "SECRETKEY123"
    end
  end

  test "send_status refuses another user's cash-out, a managed one, and reports one not yet sent" do
    with_cdp_ramp do
      theirs = sending_ramp(user: users(:sam))
      managed = create_ramp(wallet_mode: "web2")
      fresh = create_ramp(wallet_mode: "web3")
      log_in_as @user

      client = status_post(theirs)
      assert_response :not_found
      assert_empty client.status_calls, "no provider call is spent on a row that is not the viewer's"

      status_post(managed)
      assert_response :unprocessable_entity

      client = status_post(fresh)
      assert_equal "idle", JSON.parse(response.body)["state"]
      assert_empty client.status_calls
    end
  end

  test "send_status is limited per wallet" do
    with_cdp_ramp do
      ramp = sending_ramp
      log_in_as @user

      Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
        travel_to Time.zone.at(Time.current.to_i / 60 * 60) do
          60.times { status_post(ramp) }
          assert_response :success
          status_post(ramp)
          assert_response :too_many_requests
        end
      end
    end
  end

  # ── the Phantom retry: prepare_send for a row whose send is dead ─────────
  #
  # THE DEFECT (found in review of turf-wallet-flows-server-broadcast). After
  # a send failed or expired, the page said "start the cash-out again" and
  # called prepare_send. The row was still :sending (only #cosign rewinds it),
  # and prepare_send refused every :sending row with 422 "isn't ready to send
  # (status: sending)". So the re-arm in #cosign could not be reached from
  # the page, and a player whose send failed could not retry.

  def prepare_post(ramp, vault:, statuses: {}, status_raises: nil, block_height: nil)
    fake_client = FakeSolanaClient.new(statuses, account_infos: { @to_address => token_account_info },
                                                 status_raises: status_raises, block_height: block_height)
    stub_solana_client(fake_client) do
      Solana::Vault.stub :new, vault do
        post cdp_offramp_prepare_send_path, params: { partner_user_ref: ramp.partner_user_ref }, as: :json
      end
    end
  end

  test "prepare_send builds again once the recorded send FAILED on chain (the regression)" do
    with_cdp_ramp do
      ramp = sending_ramp
      log_in_as @user
      vault = FakeVault.new

      prepare_post(ramp, vault: vault, statuses: { "RelayedSig111" => failed_status })

      assert_response :success, response.body
      assert JSON.parse(response.body)["serialized_tx"].present?
      assert_equal 1, vault.offramp_unsigned_calls.size
      ramp.reload
      assert ramp.sending?, "prepare_send decides nothing: only #cosign rewinds, under the row lock"
      assert_equal "RelayedSig111", ramp.sent_signature
      assert_equal 0, ramp.failed_send_count
    end
  end

  test "prepare_send builds again once the recorded send can no longer land" do
    with_cdp_ramp do
      ramp = sending_ramp(broadcast_at: PAST_FLOOR.ago, last_valid_block_height: CEILING)
      log_in_as @user
      vault = FakeVault.new

      # Past the five-minute floor alone, it still refuses.
      prepare_post(ramp, vault: vault)
      assert_response :unprocessable_entity
      assert_empty vault.offramp_unsigned_calls, "a transfer was built on the wall clock alone"

      prepare_post(ramp, vault: vault, block_height: PAST_CEILING)

      assert_response :success, response.body
      assert_equal 1, vault.offramp_unsigned_calls.size
    end
  end

  test "prepare_send REFUSES while the recorded send may still land: no second transfer is built" do
    with_cdp_ramp do
      ramp = sending_ramp(broadcast_at: 30.seconds.ago)
      log_in_as @user
      vault = FakeVault.new

      prepare_post(ramp, vault: vault)

      assert_response :unprocessable_entity
      assert_match(/still being confirmed/, JSON.parse(response.body)["error"])
      assert_empty vault.offramp_unsigned_calls, "a transfer was built while the first could still land"
      assert ramp.reload.sending?
      assert_equal "RelayedSig111", ramp.sent_signature
    end
  end

  test "prepare_send refuses a row whose send LANDED" do
    with_cdp_ramp do
      ramp = sending_ramp
      log_in_as @user
      vault = FakeVault.new

      prepare_post(ramp, vault: vault,
                   statuses: { "RelayedSig111" => { "err" => nil, "confirmationStatus" => "confirmed" } })

      assert_response :unprocessable_entity
      assert_match(/already sent/, JSON.parse(response.body)["error"])
      assert_empty vault.offramp_unsigned_calls
    end
  end

  test "prepare_send answers busy, and builds nothing, when the status of the recorded send cannot be read" do
    with_cdp_ramp do
      ramp = sending_ramp
      log_in_as @user
      vault = FakeVault.new

      prepare_post(ramp, vault: vault, status_raises: Solana::Client::RpcError.new("HTTP 503"))

      assert_response :bad_gateway
      assert_empty vault.offramp_unsigned_calls, "an unread status is not a verdict"
      assert ramp.reload.sending?
    end
  end

  test "the retry walk: send, fail on chain, start again, and exactly one wire is ever outstanding" do
    with_cdp_ramp do
      ramp = create_ramp(wallet_mode: "web3")
      log_in_as @user
      vault = FakeVault.new

      # 1. The first attempt: prepare, sign, cosign. The server sends.
      prepare_post(ramp, vault: vault)
      assert_response :success, response.body
      cosign_post(ramp, vault: vault)
      assert_response :success, response.body
      first = ramp.reload.sent_signature
      assert ramp.sending?
      assert first.present?

      # 2. While it may still land, neither door opens.
      prepare_post(ramp, vault: vault)
      assert_response :unprocessable_entity
      cosign_post(ramp, vault: vault)
      assert_response :unprocessable_entity
      assert_equal 1, vault.offramp_cosign_calls.size, "a second wire was house-signed while the first could still land"
      assert_equal 1, vault.offramp_unsigned_calls.size

      # 3. The chain says it failed. The page is told, and says start again.
      dead = { first => failed_status }
      status_post(ramp, statuses: dead)
      assert_equal "failed", JSON.parse(response.body)["state"]
      assert_match(/start the cash-out again/, JSON.parse(response.body)["message"])

      # 4. Starting again works end to end: prepare (422 before this fix),
      #    then the counted re-arm in #cosign.
      prepare_post(ramp, vault: vault, statuses: dead)
      assert_response :success, response.body
      cosign_post(ramp, vault: vault, statuses: dead)
      assert_response :success, response.body

      ramp.reload
      assert ramp.sending?
      assert_equal 1, ramp.failed_send_count, "the house-paid failure is counted once, by #cosign"
      assert_equal 2, vault.offramp_cosign_calls.size
    end
  end

  test "send_status logs the error it swallows, with no provider URL" do
    with_cdp_ramp do
      ramp = sending_ramp
      log_in_as @user
      logged = []

      boom = ->(*) { raise "exploded at https://mainnet.helius-rpc.com/?api-key=TEST-SENTINEL-NOT-A-REAL-KEY-0000" }
      Rails.logger.stub :warn, ->(message = nil, &block) { logged << (message || block&.call).to_s } do
        Solana::SignedRelay.stub :new, boom do
          status_post(ramp)
        end
      end

      assert_response :success
      assert_equal "pending", JSON.parse(response.body)["state"]
      line = logged.find { |entry| entry.include?("[cdp][send_status]") }
      assert line, "the swallowed error left no log line"
      assert_match(/RuntimeError/, line)
      assert_no_match(/TEST-SENTINEL/, line)
    end
  end
end

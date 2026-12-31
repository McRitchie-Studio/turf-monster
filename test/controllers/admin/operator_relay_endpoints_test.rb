require "test_helper"
require "minitest/mock"

# [integration] The operator's vault relay, through its endpoints:
#
#   POST /admin/vault_state/{pause,unpause}  build, and seal the relay ticket
#   POST /admin/vault_state/relay            verify, simulate, send
#   POST /admin/vault_state/relay_status     what the chain says
#   POST /admin/vault_init/{build,relay,relay_status}
#
# THE DEFECT. The pages sent the signed wire from the operator's browser, on
# the endpoint the server handed them. On mainnet that endpoint answers 403 to
# a browser, so the emergency pause was signed and never sent.
#
# The RPC is a RelayStubClient. The wires are real: built by the real
# Solana::Vault, signed with a key this test holds standing in for the
# operator's Phantom. The server's own key signs only inside the build, as it
# did before this change.
class Admin::OperatorRelayEndpointsTest < ActionDispatch::IntegrationTest
  SENTINEL = "TEST-SENTINEL-NOT-A-REAL-KEY-0000".freeze
  KEYED = "https://mainnet.helius-rpc.com/?api-key=#{SENTINEL}".freeze

  setup do
    @admin = users(:alex)
    @client = RelayStubClient.new
    @cosigner = Solana::Keypair.generate
    @extra = Solana::Keypair.generate
    @paused = false
  end

  # The real vault on the stub client, with the one read no stub client can
  # answer (the VaultState account) answered here.
  def vault
    paused = @paused
    initialized = !@uninitialized
    hang = @state_read_hangs
    Solana::Vault.new(client: @client).tap do |vault|
      vault.define_singleton_method(:read_vault_state) do |**|
        sleep 5 if hang
        initialized ? { paused: paused } : nil
      end
    end
  end

  # The app with the stub RPC, and the test's wallets seated as vault signers.
  def on_stub_chain
    seated = Solana::Config::MULTISIG_SIGNERS + [@cosigner.to_base58, @extra.to_base58]
    stubbed_vault = vault
    Solana::Vault.stub :new, stubbed_vault do
      Solana::Config.stub :client, @client do
        Solana::Config::MULTISIG_SIGNERS.stub :include?, ->(key) { seated.include?(key) } do
          Solana::CosignPlan.stub :eligible_cosigners, seated do
            yield
          end
        end
      end
    end
  end

  def sign(wire, *wallets)
    bytes = Base64.strict_decode64(wire)
    wallets.each_with_index do |wallet, index|
      bytes = Solana::Transaction.cosign_wire(bytes, signer: wallet, require_complete: index == wallets.size - 1)
    end
    Base64.strict_encode64(bytes)
  end

  def build_pause(reason: "settle bug")
    post admin_pause_vault_state_path, params: { cosigner_pubkey: @cosigner.to_base58, reason: reason }, as: :json
    assert_response :success, response.body
    response.parsed_body
  end

  def relay(ticket, signed, path: admin_relay_vault_state_path)
    post path, params: { relay_ticket: ticket, signed_tx: signed }, as: :json
    response.parsed_body
  end

  def relay_status(ticket, path: admin_relay_status_vault_state_path)
    post path, params: { relay_ticket: ticket }, as: :json
    response.parsed_body
  end

  # ── who may call ─────────────────────────────────────────────────────────

  RELAY_PATHS = %i[admin_relay_vault_state_path admin_relay_status_vault_state_path
                   admin_relay_vault_init_path admin_relay_status_vault_init_path].freeze

  test "a non-admin is turned away from every relay endpoint before anything runs" do
    log_in_as(users(:jordan))
    on_stub_chain do
      RELAY_PATHS.each do |path|
        post send(path), params: { relay_ticket: "x", signed_tx: "y" }, as: :json
        assert_response :redirect, "#{path} answered a non-admin"
      end
    end
    assert_empty @client.calls, "a non-admin's request reached the RPC"
  end

  test "a signed-out request is turned away from every relay endpoint" do
    on_stub_chain do
      RELAY_PATHS.each do |path|
        post send(path), params: { relay_ticket: "x", signed_tx: "y" }, as: :json
        assert_includes [302, 401], response.status, "#{path} answered a signed-out request"
        assert_nil response.parsed_body.try(:[], "state")
      end
    end
    assert_empty @client.calls
  end

  test "a non-admin cannot relay a ticket an admin built" do
    log_in_as(@admin)
    built = on_stub_chain { build_pause }
    signed = sign(built["serialized_tx"], @cosigner)

    delete logout_path
    log_in_as(users(:jordan))
    on_stub_chain do
      post admin_relay_vault_state_path, params: { relay_ticket: built["relay_ticket"], signed_tx: signed }, as: :json
    end

    assert_response :redirect
    assert_empty @client.sent
  end

  # ── the pause walk ───────────────────────────────────────────────────────

  test "pause: the server builds, the operator signs, the server sends and reports each state" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      assert built["relay_ticket"].present?, "the build did not seal a relay ticket"
      signed = sign(built["serialized_tx"], @cosigner)

      sent = relay(built["relay_ticket"], signed)
      assert_response :success, response.body
      assert_equal "sent_unconfirmed", sent["state"]
      assert_equal Solana::SignedRelay.built_signature(built["serialized_tx"]), sent["tx_signature"]
      assert_equal [signed], @client.sent, "the server did not send exactly the wire the operator signed"

      assert_equal "sent_unconfirmed", relay_status(built["relay_ticket"])["state"]

      @client.status = RelayStubClient::CONFIRMED
      confirmed = relay_status(built["relay_ticket"])
      assert_equal "confirmed", confirmed["state"]
      assert_equal sent["tx_signature"], confirmed["tx_signature"]

      # A replay: the chain already knows the signature, so nothing is sent.
      assert_equal "confirmed", relay(built["relay_ticket"], signed)["state"]
      assert_equal 1, @client.sent.size, "the replay sent the wire a second time"
    end
  end

  test "pause: a failure on chain is reported with the chain's own error" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner))

      @client.status = { "err" => { "InstructionError" => [2, { "Custom" => 6046 }] }, "confirmationStatus" => "confirmed" }
      failed = relay_status(built["relay_ticket"])

      assert_equal "failed", failed["state"]
      assert_equal({ "InstructionError" => [2, { "Custom" => 6046 }] }, failed["chain_error"])
      assert_match(/InsufficientSigners/, failed["detail"])
    end
  end

  test "pause: a program refusal in simulation answers NOT SENT with the error, and sends nothing" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      @client.simulation = { "err" => { "InstructionError" => [2, { "Custom" => 6046 }] }, "logs" => [] }
      answer = relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner))

      assert_response :success
      assert_equal "not_sent", answer["state"]
      assert_match(/NOT SENT/, answer["message"])
      assert_match(/6046/, answer["detail"])
      assert_empty @client.sent
    end
  end

  test "pause: an RPC that fails the status read answers STATUS UNREAD, never a quiet pending" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner))

      @client.status = Solana::Client::RpcError.new("HTTP 503 from #{KEYED}")
      answer = relay_status(built["relay_ticket"])

      assert_equal "status_unread", answer["state"]
      assert_no_match(/#{SENTINEL}|helius/, response.body)
    end
  end

  test "pause: a send with no clean answer is SEND UNCLEAR, and no provider URL reaches the page" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      @client.send_answer = Solana::Client::RpcError.new("Net::ReadTimeout from #{KEYED}")
      answer = relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner))

      assert_equal "send_unclear", answer["state"]
      assert_no_match(/#{SENTINEL}|helius/, response.body)
    end
  end

  test "pause: an error inside the relay answers SEND UNCLEAR with no secret, and is recorded" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      signed = sign(built["serialized_tx"], @cosigner)
      boom = ->(*, **) { raise "exploded talking to #{KEYED}" }

      assert_difference -> { ErrorLog.count }, 1 do
        Solana::OperatorRelay.stub :new, Struct.new(:x) { define_method(:relay!, &boom) }.new do
          relay(built["relay_ticket"], signed)
        end
      end

      assert_response :internal_server_error
      assert_equal "send_unclear", response.parsed_body["state"]
      assert_no_match(/#{SENTINEL}|helius/, response.body)
    end
  end

  # ── each refusal, through the endpoint ───────────────────────────────────

  def assert_not_sent
    assert_response :unprocessable_entity, response.body
    assert_equal "not_sent", response.parsed_body["state"]
    assert_match(/NOT SENT|nothing was sent/i, response.parsed_body["message"])
    assert_empty @client.sent, "a refused wire was sent"
  end

  test "refuses a wire the operator's wallet did not sign" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      relay(built["relay_ticket"], built["serialized_tx"])
      assert_not_sent
      assert_no_match(/signature_missing|slot/, response.body, "the answer names the check that tripped")
    end
  end

  test "refuses the wrong authority: a pause another wallet signed" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      theirs = vault.build_pause_vault(cosigner_pubkey: @extra.to_base58, reason: "settle bug")[:serialized_tx]
      relay(built["relay_ticket"], sign(theirs, @extra))
      assert_not_sent
    end
  end

  test "refuses a wire with an extra instruction, another program, or another blockhash" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      message = Solana::WireMessage.parse_base64(built["serialized_tx"])
      admin_key = Solana::Keypair.admin
      vault_ix = message.instructions.last
      accounts = vault_ix[:accounts].map do |key|
        { pubkey: key, is_signer: [admin_key.public_key_bytes.b, @cosigner.public_key_bytes.b].include?(key), is_writable: true }
      end
      forge = lambda do |blockhash: message.recent_blockhash_base58, program: vault_ix[:program_id], extra: false|
        tx = Solana::Transaction.new
        tx.set_recent_blockhash(blockhash)
        tx.add_signer(admin_key)
        tx.add_signer(@cosigner)
        message.instructions.first(2).each { |ix| tx.add_instruction(program_id: ix[:program_id], accounts: [], data: ix[:data]) }
        tx.add_instruction(program_id: program, accounts: accounts, data: vault_ix[:data])
        if extra
          tx.add_instruction(program_id: Solana::Transaction::SYSTEM_PROGRAM_ID,
                             accounts: [{ pubkey: admin_key.public_key_bytes, is_signer: true, is_writable: true },
                                        { pubkey: @cosigner.public_key_bytes, is_signer: false, is_writable: true }],
                             data: [2].pack("L<") + [1_000_000].pack("Q<"))
        end
        Base64.strict_encode64(tx.serialize)
      end

      relay(built["relay_ticket"], forge.call(extra: true))
      assert_not_sent
      relay(built["relay_ticket"], forge.call(program: Solana::Keypair.generate.public_key_bytes))
      assert_not_sent
      relay(built["relay_ticket"], forge.call(blockhash: Solana::Keypair.generate.to_base58))
      assert_not_sent
      assert_equal 0, @client.count(:simulate_transaction), "a refused wire was simulated"
    end
  end

  test "refuses a ticket too old to send, a tampered ticket, and none at all" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      signed = sign(built["serialized_tx"], @cosigner)

      relay("", signed)
      assert_not_sent
      relay("#{built['relay_ticket']}x", signed)
      assert_not_sent

      travel_to Time.current + Solana::OperatorRelay::RELAY_WINDOW + 5.seconds do
        relay(built["relay_ticket"], signed)
        assert_not_sent
        assert_match(/too old/, response.parsed_body["message"])
      end
    end
  end

  test "refuses a pause ticket at the vault-init relay, and an init ticket at the vault-state relay" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner), path: admin_relay_vault_init_path)
      assert_not_sent
    end
  end

  test "refuses another admin's ticket" do
    other = users(:jordan)
    other.update_columns(role: "admin")
    log_in_as(@admin)
    built = on_stub_chain { build_pause }
    signed = sign(built["serialized_tx"], @cosigner)

    delete logout_path
    log_in_as(other)
    on_stub_chain do
      relay(built["relay_ticket"], signed)
      assert_not_sent
    end
  end

  # ── unpause and initialize ───────────────────────────────────────────────

  test "unpause: both of the operator's wallets sign, the server sends" do
    @paused = true
    log_in_as(@admin)
    on_stub_chain do
      post admin_unpause_vault_state_path,
           params: { cosigner_pubkey: @cosigner.to_base58, extra_cosigners: [@extra.to_base58] }, as: :json
      assert_response :success, response.body
      built = response.parsed_body

      one_short = Base64.strict_encode64(
        Solana::Transaction.cosign_wire(Base64.strict_decode64(built["serialized_tx"]), signer: @cosigner, require_complete: false)
      )
      relay(built["relay_ticket"], one_short)
      assert_not_sent

      signed = sign(built["serialized_tx"], @cosigner, @extra)
      assert_equal "sent_unconfirmed", relay(built["relay_ticket"], signed)["state"]
      assert_equal [signed], @client.sent
    end
  end

  test "initialize: the creator signs, the server sends, and the status is read from the chain" do
    @uninitialized = true
    log_in_as(@admin)
    on_stub_chain do
      signers = [@cosigner, @extra, Solana::Keypair.generate].map(&:to_base58)
      post admin_build_vault_init_path,
           params: { creator_pubkey: @cosigner.to_base58, signer_1: signers[0], signer_2: signers[1], signer_3: signers[2],
                     threshold: 2, treasury_authority: Solana::Keypair.generate.to_base58 }, as: :json
      assert_response :success, response.body
      built = response.parsed_body
      signed = sign(built["serialized_tx"], @cosigner)

      # Not at the vault-state relay: that page serves pause and unpause only.
      relay(built["relay_ticket"], signed)
      assert_not_sent

      sent = relay(built["relay_ticket"], signed, path: admin_relay_vault_init_path)
      assert_equal "sent_unconfirmed", sent["state"]
      assert_equal [signed], @client.sent

      @client.status = RelayStubClient::CONFIRMED
      assert_equal "confirmed", relay_status(built["relay_ticket"], path: admin_relay_status_vault_init_path)["state"]
    end
  end

  # ── the throttle ─────────────────────────────────────────────────────────

  test "the relay is throttled per admin, and a throttled relay sends nothing" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      signed = sign(built["serialized_tx"], @cosigner)

      Rails.stub :cache, ActiveSupport::Cache::MemoryStore.new do
        travel_to Time.zone.at(Time.current.to_i / 60 * 60) do
          Admin::OperatorRelayActions::RELAY_LIMIT.times { relay(built["relay_ticket"], signed) }
          assert_response :success
          sends = @client.sent.size
          relay(built["relay_ticket"], signed)

          assert_response :too_many_requests
          assert_equal "not_sent", response.parsed_body["state"]
          assert_equal sends, @client.sent.size
        end
      end
    end
  end

  test "a throttled status read answers STATUS UNREAD, never NOT SENT for a wire that was sent" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner))

      Rails.stub :cache, ActiveSupport::Cache::MemoryStore.new do
        travel_to Time.zone.at(Time.current.to_i / 60 * 60) do
          (Admin::OperatorRelayActions::STATUS_LIMIT + 1).times { relay_status(built["relay_ticket"]) }
          assert_response :too_many_requests
          assert_equal "status_unread", response.parsed_body["state"]
        end
      end
    end
  end

  # ── a provider that never answers ────────────────────────────────────────
  #
  # THE DEFECT. Nothing bounded the brake's RPC calls on the wall clock, so a
  # provider that took a request and never answered held the pause for
  # minutes. The stub here hangs for five seconds at the step named; the
  # budgets are cut to fractions of a second, and each test reads the clock.

  def timed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  def with_short_relay_budget
    service = Solana::OperatorRelay.new(client: @client, pre_send_budget: 0.3, send_budget: 0.4, status_budget: 0.3)
    Solana::OperatorRelay.stub(:new, service) { yield }
  end

  test "pause: a provider that hangs at every step of the relay answers SEND UNCLEAR inside the budget" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      signed = sign(built["serialized_tx"], @cosigner)
      @client.status = @client.simulation = @client.send_answer = RelayStubClient::HANG

      took = with_short_relay_budget { timed { relay(built["relay_ticket"], signed) } }

      assert_response :success, response.body
      assert_equal "send_unclear", response.parsed_body["state"]
      assert_match(/did not answer the send/, response.parsed_body["message"])
      assert_match(/were skipped/, response.parsed_body["message"])
      assert_equal Solana::SignedRelay.built_signature(built["serialized_tx"]), response.parsed_body["tx_signature"]
      assert_equal [signed], @client.sent
      assert_operator took, :<, 0.7 + 1.5, "the relay endpoint took #{took.round(2)}s"

      took = with_short_relay_budget { timed { relay_status(built["relay_ticket"]) } }
      assert_equal "status_unread", response.parsed_body["state"]
      assert_operator took, :<, 0.3 + 1.5, "the status endpoint took #{took.round(2)}s"
    end
  end

  test "pause: a provider that hangs on the build answers in seconds that nothing was built or sent" do
    log_in_as(@admin)
    @state_read_hangs = true

    on_stub_chain do
      stub_const(Admin::OperatorRelayActions, :BUILD_BUDGET, 0.3) do
        took = timed do
          post admin_pause_vault_state_path, params: { cosigner_pubkey: @cosigner.to_base58, reason: "settle bug" }, as: :json
        end

        assert_response :unprocessable_entity
        assert_match(/did not answer in 0.3 seconds, so nothing was built and nothing was sent/, response.parsed_body["error"])
        assert_operator took, :<, 0.3 + 1.5, "the build took #{took.round(2)}s"
      end
    end
  end

  test "pause: a block height that hangs after the build costs two seconds at most, and the ticket still relays" do
    log_in_as(@admin)
    on_stub_chain do
      @client.block_height = RelayStubClient::HANG
      built = nil
      stub_const(Admin::OperatorRelayActions, :CEILING_BUDGET, 0.3) do
        took = timed { built = build_pause }
        assert_operator took, :<, 0.3 + 1.5, "the build took #{took.round(2)}s"
      end

      assert_equal "sent_unconfirmed", relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner))["state"]
    end
  end

  # ── the cache store is down ──────────────────────────────────────────────
  #
  # THE DEFECT. The brake's pages read the cache for the navbar and delete a
  # cache key in the confirm step, and each of those raised when the store
  # raised: the page answered 500 and a confirmed pause answered 422.
  # Production's Redis store swallows its own errors, so this was latent; the
  # brake must not depend on that.

  def page_state
    { pda: "vault-pda", threshold: 2, signers: Solana::Config::MULTISIG_SIGNERS, paused: false,
      usdc_mint: Solana::Config::USDC_MINT, usdt_mint: Solana::Config::USDT_MINT,
      vault_usdc: "11111111111111111111111111111111", vault_usdt: "11111111111111111111111111111111",
      treasury_authority: "11111111111111111111111111111111", accepted_currencies: [] }
  end

  test "the two operator pages render with the cache store down" do
    log_in_as @admin
    @admin.update_columns(web3_solana_address: @cosigner.to_base58)
    state = page_state
    fake = FakeVault.new
    fake.define_singleton_method(:read_vault_state) { |**| state }
    dead = DeadCacheStore.new

    Solana::Vault.stub :new, fake do
      Rails.stub :cache, dead do
        get admin_vault_state_path
        assert_response :success, "/admin/vault_state with the cache down"
        assert_select "#vault-pause-btn"

        get admin_vault_init_path
        assert_response :success, "/admin/vault_init with the cache down"
      end
    end
    assert_operator dead.calls, :>, 0, "CONTROL: the pages asked the dead store for something"
  end

  test "pause: build, relay, status and confirm all work with the cache store down" do
    log_in_as(@admin)
    dead = DeadCacheStore.new

    on_stub_chain do
      Rails.stub :cache, dead do
        built = build_pause
        sent = relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner))
        assert_equal "sent_unconfirmed", sent["state"]

        @client.status = RelayStubClient::CONFIRMED
        assert_equal "confirmed", relay_status(built["relay_ticket"])["state"]

        Solana::TxVerifier.stub :verify!, true do
          post admin_confirm_vault_state_path, as: :json, params: {
            cosigner_pubkey: @cosigner.to_base58, tx_signature: sent["tx_signature"], instruction: "pause",
            relay_ticket: built["relay_ticket"]
          }
        end
        assert_response :success, response.body
        assert_equal "ok", response.parsed_body["status"]
      end
    end
    assert_operator dead.calls, :>, 0, "CONTROL: the walk asked the dead store for something"
  end

  test "vault init: confirm answers ok with the cache store down" do
    log_in_as(@admin)
    @uninitialized = true
    signers = [@cosigner, @extra, Solana::Keypair.generate].map(&:to_base58)

    on_stub_chain do
      Rails.stub :cache, DeadCacheStore.new do
        post admin_build_vault_init_path, as: :json, params: {
          creator_pubkey: @cosigner.to_base58, signer_1: signers[0], signer_2: signers[1], signer_3: signers[2],
          threshold: 2, treasury_authority: Solana::Keypair.generate.to_base58
        }
        assert_response :success, response.body
        built = response.parsed_body
        sent = relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner), path: admin_relay_vault_init_path)

        Solana::TxVerifier.stub :verify!, true do
          post admin_confirm_vault_init_path, as: :json, params: {
            creator_pubkey: @cosigner.to_base58, tx_signature: sent["tx_signature"], relay_ticket: built["relay_ticket"]
          }
        end
        assert_response :success, response.body
      end
    end
  end

  # ── the builds answer with no endpoint ───────────────────────────────────

  test "no build, relay or status answer carries an RPC endpoint" do
    log_in_as(@admin)
    on_stub_chain do
      built = build_pause
      assert_no_match(/rpc_url|solana\.com|helius/, response.body)
      relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner))
      assert_no_match(/rpc_url|solana\.com|helius/, response.body)
      relay_status(built["relay_ticket"])
      assert_no_match(/rpc_url|solana\.com|helius/, response.body)
    end
  end

  # ── confirm is pinned to the build ──────────────────────────────────────

  test "confirm, given the build's ticket, verifies that transaction and its whole instruction data" do
    log_in_as(@admin)
    seen = []
    verify = ->(**kwargs) { seen << kwargs; true }

    on_stub_chain do
      built = build_pause(reason: "settle bug")
      signature = relay(built["relay_ticket"], sign(built["serialized_tx"], @cosigner))["tx_signature"]
      confirm = lambda do |overrides = {}|
        post admin_confirm_vault_state_path, as: :json, params: {
          cosigner_pubkey: @cosigner.to_base58, tx_signature: signature, instruction: "pause",
          relay_ticket: built["relay_ticket"]
        }.merge(overrides)
      end

      Solana::TxVerifier.stub :verify!, verify do
        confirm.call
        assert_response :success, response.body
        expected = Solana::OperatorRelay.instruction_data("pause", { "reason" => "settle bug" })
        assert_equal expected.b, seen.first[:instruction_data].b, "the pause reason is not pinned"
        assert_equal signature, seen.first[:signature]

        seen.clear
        confirm.call(tx_signature: Solana::Keypair.encode_base58(SecureRandom.random_bytes(64)))
        assert_response :unprocessable_entity
        assert_match(/not the transaction this page built/, response.parsed_body["error"])

        confirm.call(instruction: "unpause")
        assert_response :unprocessable_entity

        confirm.call(cosigner_pubkey: @extra.to_base58)
        assert_response :unprocessable_entity

        confirm.call(relay_ticket: built["relay_ticket"] + "x")
        assert_response :unprocessable_entity
        assert_empty seen, "a confirm that does not match the build reached the verifier"
      end
    end
  end

  # ── where the operator's page may connect ───────────────────────────────

  def connect_src(header)
    header.to_s.split(";").map(&:strip).find { |directive| directive.start_with?("connect-src ") }.to_s.split(" ").drop(1)
  end

  test "the two vault pages ENFORCE a connect-src that names its hosts, in every environment" do
    log_in_as @admin
    state = { pda: "vault-pda", threshold: 2, signers: Solana::Config::MULTISIG_SIGNERS, paused: false,
              usdc_mint: Solana::Config::USDC_MINT, usdt_mint: Solana::Config::USDT_MINT,
              vault_usdc: "11111111111111111111111111111111", vault_usdt: "11111111111111111111111111111111",
              treasury_authority: "11111111111111111111111111111111", accepted_currencies: [] }
    vault = FakeVault.new
    vault.define_singleton_method(:read_vault_state) { |**| state }

    Solana::Vault.stub :new, vault do
      [admin_vault_state_path, admin_vault_init_path].each do |path|
        get path
        assert_response :success

        enforced = response.headers["Content-Security-Policy"]
        assert enforced, "#{path}: the policy is report-only, so the browser blocks nothing"
        [enforced, response.headers["Content-Security-Policy-Report-Only"]].each do |header|
          sources = connect_src(header)
          assert_includes sources, "'self'", path
          assert_not_includes sources, "https:", "#{path}: any https host is back, which admits every RPC provider"
          assert_not_includes sources, "wss:", path
          assert_empty sources.grep(/solana|helius|rpc/i), "#{path}: an RPC host is named"
          assert_empty sources.reject { |s| s == "'self'" || s.start_with?("https://*.") }, path
        end
      end
    end
  end

  test "a page that is not the operator's keeps the app-wide connect-src" do
    log_in_as @admin
    get root_path

    assert_nil response.headers["Content-Security-Policy"], "the app policy is report-only outside production"
    assert_includes connect_src(response.headers["Content-Security-Policy-Report-Only"]), "https:"
  end
end

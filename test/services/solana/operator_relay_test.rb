require "test_helper"

# [unit] Solana::OperatorRelay against a stubbed RPC: the pause, unpause and
# initialize wires it admits, each one it refuses, and exactly what it tells
# the operator after a send.
#
# Every wire is a real transaction built by the real Solana::Vault and signed
# by keys the test holds. A forged wire is signed by EVERY key it names, so it
# is refused by the check that names it and not by a bad signature.
class Solana::OperatorRelayTest < ActiveSupport::TestCase
  include ActiveSupport::Testing::TimeHelpers

  ADMIN_ID = 7
  REASON = "settle bug".freeze

  setup do
    @client = RelayStubClient.new
    @vault = Solana::Vault.new(client: @client)
    @service = Solana::OperatorRelay.new(client: @client)
    @admin = Solana::Keypair.admin
    @cosigner = Solana::Keypair.generate
    @extra = Solana::Keypair.generate
    @built = @vault.build_pause_vault(cosigner_pubkey: @cosigner.to_base58, reason: REASON)[:serialized_tx]
    @facts = { fee_payer: @admin.to_base58, cosigner: @cosigner.to_base58, reason: REASON }
    @ticket = ticket("pause", @built, @facts)
  end

  # `ceiling:` is the last valid block height sealed into the ticket at the
  # build; nil is a ticket built while the height could not be read.
  def ticket(action, wire, facts, admin_id: ADMIN_ID, ceiling: nil)
    Solana::OperatorRelay.issue(action: action, wire: wire, admin_id: admin_id, facts: facts,
                                last_valid_block_height: ceiling)
  end

  # Fill each wallet's slot of a built wire, as Phantom does. Base64, the form
  # cosign_signatures.js posts.
  def sign(wire, *wallets)
    bytes = Base64.strict_decode64(wire)
    wallets.each_with_index do |wallet, index|
      bytes = Solana::Transaction.cosign_wire(bytes, signer: wallet, require_complete: index == wallets.size - 1)
    end
    Base64.strict_encode64(bytes)
  end

  def relay(signed, token: @ticket, admin_id: ADMIN_ID, **options)
    @service.relay!(token: token, signed_wire: signed, admin_id: admin_id, **options)
  end

  def refused(signed, **options)
    assert_raises(Solana::OperatorRelay::Refused) { relay(signed, **options) }.tap do
      assert_empty @client.sent, "a refused wire was sent"
      assert_equal 0, @client.count(:simulate_transaction), "a refused wire was simulated"
    end.reason
  end

  def built_message(wire = @built)
    Solana::WireMessage.parse_base64(wire)
  end

  # The built vault instruction, as Transaction#add_instruction takes it.
  def built_instruction(wire = @built, signers: [@admin.to_base58, @cosigner.to_base58])
    ix = built_message(wire).instructions.last
    {
      program_id: ix[:program_id],
      accounts: ix[:accounts].map do |key|
        { pubkey: key, is_signer: signers.include?(Solana::Keypair.encode_base58(key)), is_writable: true }
      end,
      data: ix[:data]
    }
  end

  # A fully signed transaction that is NOT the built one, on its blockhash
  # unless told otherwise, carrying the built ComputeBudget pair.
  def forged(signers: [@admin, @cosigner], blockhash: built_message.recent_blockhash_base58)
    tx = Solana::Transaction.new
    tx.set_recent_blockhash(blockhash)
    signers.each { |key| tx.add_signer(key) }
    built_message.instructions.first(2).each { |ix| tx.add_instruction(program_id: ix[:program_id], accounts: [], data: ix[:data]) }
    yield tx
    Base64.strict_encode64(tx.serialize)
  end

  # ── the pin and the builders agree ───────────────────────────────────────

  test "the expected pause, unpause and initialize data are what the builders put on the wire" do
    assert_equal built_message.instructions.last[:data],
                 Solana::OperatorRelay.instruction_data("pause", @facts.stringify_keys).b

    unpause = @vault.build_unpause_vault(cosigner_pubkey: @cosigner.to_base58, extra_cosigners: [@extra.to_base58])[:serialized_tx]
    assert_equal built_message(unpause).instructions.last[:data], Solana::OperatorRelay.instruction_data("unpause", {}).b

    signers = [@cosigner, @extra, Solana::Keypair.generate].map(&:to_base58)
    treasury = Solana::Keypair.generate.to_base58
    init = @vault.build_initialize_vault(creator_pubkey: @cosigner.to_base58, signers: signers, threshold: 2,
                                         treasury_authority: treasury)[:serialized_tx]
    assert_equal built_message(init).instructions.last[:data],
                 Solana::OperatorRelay.instruction_data("initialize", "signers" => signers, "threshold" => 2,
                                                                      "treasury_authority" => treasury).b
  end

  test "a builder's transaction signature is the one recorded at build, whoever signs after" do
    # A transaction's id is its fee payer's signature. The builders sign that
    # slot, so the id is known before any wallet sees the wire, and a wallet's
    # signature cannot change it.
    recorded = Solana::SignedRelay.built_signature(@built)
    assert recorded.present?
    assert_equal recorded, built_message(sign(@built, @cosigner)).signature

    unpause = @vault.build_unpause_vault(cosigner_pubkey: @cosigner.to_base58, extra_cosigners: [@extra.to_base58])[:serialized_tx]
    assert_equal Solana::SignedRelay.built_signature(unpause), built_message(sign(unpause, @cosigner, @extra)).signature

    wallet = Solana::Keypair.generate
    rename = @vault.build_set_username(wallet.to_base58, "pinnedname")[:serialized_tx]
    assert_equal Solana::SignedRelay.built_signature(rename), built_message(sign(rename, wallet)).signature
  end

  # ── what it sends ────────────────────────────────────────────────────────

  test "pause: verifies, simulates and sends the wire the operator signed, once" do
    signed = sign(@built, @cosigner)
    outcome = relay(signed)

    assert_equal :sent_unconfirmed, outcome.state
    assert_equal Solana::SignedRelay.built_signature(@built), outcome.signature
    assert_equal [signed], @client.sent
    assert_equal 1, @client.count(:simulate_transaction)
  end

  test "unpause: admits the wire once both of the operator's wallets have signed it" do
    built = @vault.build_unpause_vault(cosigner_pubkey: @cosigner.to_base58, extra_cosigners: [@extra.to_base58])[:serialized_tx]
    token = ticket("unpause", built, { fee_payer: @admin.to_base58, cosigner: @cosigner.to_base58, extras: [@extra.to_base58] })

    assert_equal :sent_unconfirmed, relay(sign(built, @cosigner, @extra), token: token).state
    assert_equal 1, @client.sent.size
  end

  test "unpause: refuses a wire one wallet short" do
    built = @vault.build_unpause_vault(cosigner_pubkey: @cosigner.to_base58, extra_cosigners: [@extra.to_base58])[:serialized_tx]
    token = ticket("unpause", built, { fee_payer: @admin.to_base58, cosigner: @cosigner.to_base58, extras: [@extra.to_base58] })
    one_short = Base64.strict_encode64(
      Solana::Transaction.cosign_wire(Base64.strict_decode64(built), signer: @cosigner, require_complete: false)
    )

    assert_equal "signature_missing", refused(one_short, token: token)
  end

  test "initialize: admits the wire the creator signed" do
    signers = [@cosigner, @extra, Solana::Keypair.generate].map(&:to_base58)
    treasury = Solana::Keypair.generate.to_base58
    built = @vault.build_initialize_vault(creator_pubkey: @cosigner.to_base58, signers: signers, threshold: 2,
                                          treasury_authority: treasury)[:serialized_tx]
    token = ticket("initialize", built, { fee_payer: @admin.to_base58, creator: @cosigner.to_base58, signers: signers,
                                          threshold: 2, treasury_authority: treasury })

    assert_equal :sent_unconfirmed, relay(sign(built, @cosigner), token: token).state
  end

  test "initialize: refuses a wire that seats other signers than the ticket names" do
    signers = [@cosigner, @extra, Solana::Keypair.generate].map(&:to_base58)
    treasury = Solana::Keypair.generate.to_base58
    built = @vault.build_initialize_vault(creator_pubkey: @cosigner.to_base58, signers: signers, threshold: 2,
                                          treasury_authority: treasury)[:serialized_tx]
    # The ticket's facts are the second, independent source. A ticket whose
    # facts disagree with its own wire is refused, whatever was signed.
    token = ticket("initialize", built, { fee_payer: @admin.to_base58, creator: @cosigner.to_base58,
                                          signers: signers.reverse, threshold: 2, treasury_authority: treasury })

    assert_equal "wrong_instruction", refused(sign(built, @cosigner), token: token)
  end

  # ── what it refuses ──────────────────────────────────────────────────────

  test "refuses a wire the operator's wallet has not signed: it cannot fill a slot" do
    assert_equal "signature_missing", refused(@built)
  end

  test "refuses a forged wallet signature" do
    bytes = Base64.strict_decode64(sign(@built, @cosigner)).b
    bytes[1 + 64, 64] = SecureRandom.random_bytes(64)
    assert_equal "signature_invalid", refused(Base64.strict_encode64(bytes))
  end

  test "refuses the wrong authority: a pause signed by another wallet" do
    other = Solana::Keypair.generate
    theirs = @vault.build_pause_vault(cosigner_pubkey: other.to_base58, reason: REASON)[:serialized_tx]

    assert_equal "signer_set_mismatch", refused(sign(theirs, other))
  end

  test "refuses a ticket whose facts name a cosigner the wire does not" do
    other = Solana::Keypair.generate
    token = ticket("pause", @built, @facts.merge(cosigner: other.to_base58))

    assert_equal "built_wire_signer_mismatch", refused(sign(@built, @cosigner), token: token)
  end

  test "refuses a ticket whose facts name another server signer than the wire's" do
    token = ticket("pause", @built, @facts.merge(fee_payer: Solana::Keypair.generate.to_base58))

    assert_equal "wrong_accounts", refused(sign(@built, @cosigner), token: token)
  end

  test "refuses an extra instruction, even one every key signed" do
    wire = forged do |tx|
      tx.add_instruction(**built_instruction)
      tx.add_instruction(program_id: Solana::Transaction::SYSTEM_PROGRAM_ID,
                         accounts: [{ pubkey: @admin.public_key_bytes, is_signer: true, is_writable: true },
                                    { pubkey: @cosigner.public_key_bytes, is_signer: false, is_writable: true }],
                         data: [2].pack("L<") + [1_000_000].pack("Q<"))
    end
    assert_equal "unexpected_instruction", refused(wire)
  end

  test "refuses the same call on another program" do
    wire = forged { |tx| tx.add_instruction(**built_instruction.merge(program_id: Solana::Keypair.generate.public_key_bytes)) }
    assert_equal "unexpected_instruction", refused(wire)
  end

  test "refuses another instruction of the app's program: an unpause against a pause ticket" do
    wire = forged do |tx|
      tx.add_instruction(**built_instruction.merge(data: Solana::Transaction.anchor_discriminator("unpause")))
    end
    assert_equal "instruction_data_mismatch", refused(wire)
  end

  test "refuses a pause with another reason than the one built" do
    wire = forged do |tx|
      tx.add_instruction(**built_instruction.merge(
        data: Solana::OperatorRelay.instruction_data("pause", "reason" => "something else")
      ))
    end
    assert_equal "instruction_data_mismatch", refused(wire)
  end

  test "refuses the built instruction on another blockhash" do
    wire = forged(blockhash: Solana::Keypair.generate.to_base58) { |tx| tx.add_instruction(**built_instruction) }
    assert_equal "blockhash_mismatch", refused(wire)
  end

  test "refuses a ticket too old to send" do
    signed = sign(@built, @cosigner)
    travel_to Time.current + Solana::OperatorRelay::RELAY_WINDOW + 1.second do
      assert_equal "ticket_stale", refused(signed)
    end
  end

  test "refuses a ticket past its life, a tampered ticket and a blank one" do
    signed = sign(@built, @cosigner)

    assert_equal "ticket_invalid", refused(signed, token: @ticket.sub(/.\z/) { |c| c == "a" ? "b" : "a" })
    assert_equal "ticket_invalid", refused(signed, token: "")
    travel_to Time.current + Solana::OperatorRelay::STATUS_WINDOW + 1.second do
      assert_equal "ticket_invalid", refused(signed)
    end
  end

  test "refuses another operator's ticket" do
    assert_equal "ticket_not_this_operator", refused(sign(@built, @cosigner), admin_id: ADMIN_ID + 1)
    assert_equal "ticket_not_this_operator", refused(sign(@built, @cosigner), admin_id: nil)
  end

  test "refuses a ticket for an action the endpoint does not serve" do
    assert_equal "ticket_wrong_action", refused(sign(@built, @cosigner), actions: %w[initialize])
  end

  test "a refusal's message never names the check that tripped" do
    error = assert_raises(Solana::OperatorRelay::Refused) { relay(@built) }

    assert_equal Solana::OperatorRelay::MESSAGES[:mismatch], error.message
    assert_no_match(/signature_missing|slot/, error.message)
  end

  # ── a replay sends nothing ───────────────────────────────────────────────

  test "a replay of a wire the chain already knows sends nothing and answers the chain's verdict" do
    signed = sign(@built, @cosigner)
    assert_equal :sent_unconfirmed, relay(signed).state

    @client.status = RelayStubClient::CONFIRMED
    assert_equal :confirmed, relay(signed).state
    assert_equal 1, @client.sent.size, "the replay sent the wire again"

    @client.status = RelayStubClient::FAILED
    assert_equal :failed, relay(signed).state
    assert_equal 1, @client.sent.size
  end

  # ── the simulation ───────────────────────────────────────────────────────

  test "a program refusal in simulation is NOT SENT, with the program's own error" do
    @client.simulation = { "err" => { "InstructionError" => [2, { "Custom" => 6046 }] }, "logs" => [] }
    outcome = relay(sign(@built, @cosigner))

    assert_equal :not_sent, outcome.state
    assert_equal({ "InstructionError" => [2, { "Custom" => 6046 }] }, outcome.err)
    assert_match(/InsufficientSigners/, outcome.detail)
    assert_match(/6046/, outcome.detail)
    assert_empty @client.sent
  end

  test "a simulation that cannot run does not stop the brake: the wire is sent under the node's preflight" do
    @client.simulation = Solana::Client::RpcError.new("HTTP 429 from https://rpc.example/?api-key=SECRET")
    signed = sign(@built, @cosigner)

    assert_equal :sent_unconfirmed, relay(signed).state
    assert_equal [signed], @client.sent
  end

  # ── what a send is known to have done ────────────────────────────────────

  test "a send the node calls too old is SEND UNCLEAR, never NOT SENT" do
    @client.send_answer = Solana::Client::RpcError.new("Transaction simulation failed: Blockhash not found")
    outcome = relay(sign(@built, @cosigner))

    assert_equal :send_unclear, outcome.state
    assert_match(/blockhash is too old/, outcome.message)
  end

  test "a send that times out is SEND UNCLEAR, and no provider URL reaches the answer" do
    @client.send_answer = Solana::Client::RpcError.new("Net::ReadTimeout from https://rpc.example/?api-key=SECRET-KEY-VALUE")
    outcome = relay(sign(@built, @cosigner))

    assert_equal :send_unclear, outcome.state
    assert_no_match(/SECRET|rpc\.example/, outcome.as_json.to_json)
  end

  test "a send the node says is already processed is SENT, UNCONFIRMED" do
    @client.send_answer = Solana::Client::RpcError.new("This transaction has already been processed")
    assert_equal :sent_unconfirmed, relay(sign(@built, @cosigner)).state
  end

  # ── the brake's time budget ──────────────────────────────────────────────
  #
  # THE DEFECT. Each of the relay's RPC calls had a 30-second read timeout and
  # up to three attempts, and nothing bounded the whole. A provider that took
  # the request and never answered held the emergency pause for minutes.
  #
  # The provider here hangs for RelayStubClient::HANG (5 seconds) at the step
  # named. Each test measures the wall clock: without the budget the relay
  # takes five seconds or more, with it a fraction of one.

  PRE_SEND = 0.3
  SEND = 0.4
  STATUS = 0.3
  # What a loaded CI box may add to a bound.
  SLACK = 1.0

  def budgeted
    Solana::OperatorRelay.new(client: @client, pre_send_budget: PRE_SEND, send_budget: SEND, status_budget: STATUS)
  end

  def timed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    [result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
  end

  def budgeted_relay(signed)
    timed { budgeted.relay!(token: @ticket, signed_wire: signed, admin_id: ADMIN_ID) }
  end

  test "the budget is twelve seconds in all, under half the router's thirty" do
    assert_equal 4, Solana::OperatorRelay::PRE_SEND_BUDGET
    assert_equal 8, Solana::OperatorRelay::SEND_BUDGET
    assert_equal 12, Solana::OperatorRelay::TOTAL_BUDGET
    assert_operator Solana::OperatorRelay::TOTAL_BUDGET, :<, 15
    assert_equal 4, Solana::OperatorRelay::STATUS_BUDGET
  end

  test "a status read that hangs is skipped at the pre-send budget, and the pause is sent" do
    @client.status = RelayStubClient::HANG
    signed = sign(@built, @cosigner)
    outcome, took = budgeted_relay(signed)

    assert_equal :sent_unconfirmed, outcome.state
    assert_equal [signed], @client.sent
    assert_equal 0, @client.count(:simulate_transaction), "the status read spent the shared budget, so no simulation ran"
    assert_match(/status read and the simulation were skipped/, outcome.message)
    assert_operator took, :>=, PRE_SEND
    assert_operator took, :<, PRE_SEND + SLACK, "the relay took #{took.round(2)}s"
  end

  test "a simulation that hangs is skipped at the pre-send budget, and the pause is sent" do
    @client.simulation = RelayStubClient::HANG
    signed = sign(@built, @cosigner)
    outcome, took = budgeted_relay(signed)

    assert_equal :sent_unconfirmed, outcome.state
    assert_equal [signed], @client.sent
    assert_match(/simulation was skipped/, outcome.message)
    assert_no_match(/status read/, outcome.message)
    assert_operator took, :<, PRE_SEND + SLACK, "the relay took #{took.round(2)}s"
  end

  test "a send that hangs is cut off at the send budget and is SEND UNCLEAR, never NOT SENT" do
    @client.send_answer = RelayStubClient::HANG
    signed = sign(@built, @cosigner)
    outcome, took = budgeted_relay(signed)

    assert_equal :send_unclear, outcome.state
    assert_equal Solana::OperatorRelay::MESSAGES[:send_no_answer], outcome.message
    assert_equal Solana::SignedRelay.built_signature(@built), outcome.signature
    assert_equal [signed], @client.sent, "the wire was handed to the node once"
    assert_operator took, :>=, SEND
    assert_operator took, :<, SEND + SLACK, "the relay took #{took.round(2)}s"
  end

  test "a provider that hangs at every step holds the relay for the total budget and no longer" do
    @client.status = RelayStubClient::HANG
    @client.simulation = RelayStubClient::HANG
    @client.send_answer = RelayStubClient::HANG
    signed = sign(@built, @cosigner)
    outcome, took = budgeted_relay(signed)

    assert_equal :send_unclear, outcome.state
    assert_match(/did not answer the send/, outcome.message)
    assert_match(/status read and the simulation were skipped/, outcome.message)
    assert_equal [signed], @client.sent
    assert_operator took, :>=, PRE_SEND + SEND
    assert_operator took, :<, PRE_SEND + SEND + SLACK, "the relay took #{took.round(2)}s"
  end

  test "a program refusal still answers NOT SENT when it comes inside the budget" do
    @client.simulation = { "err" => { "InstructionError" => [2, { "Custom" => 6046 }] }, "logs" => [] }
    outcome, = budgeted_relay(sign(@built, @cosigner))

    assert_equal :not_sent, outcome.state
    assert_empty @client.sent
  end

  test "a status poll that hangs answers STATUS UNREAD at the status budget" do
    @client.status = RelayStubClient::HANG
    outcome, took = timed { budgeted.status(token: @ticket, admin_id: ADMIN_ID) }

    assert_equal :status_unread, outcome.state
    assert_equal Solana::SignedRelay.built_signature(@built), outcome.signature
    assert_operator took, :<, STATUS + SLACK, "the status read took #{took.round(2)}s"
  end

  # The same, through the real Solana::Client and its own retries: the answer
  # comes from a connection that hangs, so the cut has to pass the gem's
  # rescue of a read timeout, its wait between attempts, and the audit hook.
  class HungHttp
    attr_accessor :use_ssl, :verify_mode, :min_version, :open_timeout, :read_timeout
    attr_reader :bodies

    def initialize(hang:)
      @hang = hang
      @bodies = []
    end

    def request(request)
      body = JSON.parse(request.body)
      @bodies << body
      if @hang.include?(body["method"])
        sleep 5
        raise Net::ReadTimeout
      end
      # A rate limit: the gem waits and posts the call again.
      Struct.new(:code, :body) { def [](_header) = nil }.new("429", "Too many requests")
    end

    def sends
      bodies.select { |body| body["method"] == "sendTransaction" }.map { |body| body["params"].first }
    end
  end

  def through_real_client(http, pre_send_budget: PRE_SEND, send_budget: SEND)
    real = Solana::Client.new(rpc_url: "https://rpc.example.test")
    service = Solana::OperatorRelay.new(client: real, pre_send_budget: pre_send_budget, send_budget: send_budget)
    Net::HTTP.stub(:new, http) { yield service }
  end

  test "the real client, hung on every call, is cut off at the total budget and records the cut" do
    http = HungHttp.new(hang: %w[getSignatureStatuses simulateTransaction sendTransaction])
    signed = sign(@built, @cosigner)
    rows = OutboundRequest.where(service: "solana_rpc", method: "sendTransaction")
    before = rows.count

    (outcome, took) = through_real_client(http) do |service|
      timed { service.relay!(token: @ticket, signed_wire: signed, admin_id: ADMIN_ID) }
    end

    assert_equal :send_unclear, outcome.state
    assert_equal [signed], http.sends
    assert_operator took, :<, PRE_SEND + SEND + SLACK, "the relay took #{took.round(2)}s"
    assert_equal before + 1, rows.count, "the send that was cut off wrote its audit row"
    row = rows.order(:id).last
    assert_equal "Solana::ClientLogger::CutOff", row.error_class
    assert_nil row.status_code, "a send that was cut off is not recorded as a 200"
  end

  # NO RETRY PRODUCES A SECOND, DIFFERENT WIRE. The gem posts a call again
  # after a rate limit. Every post of the send carries the bytes the wallet
  # returned: the relay holds no key and builds nothing.
  test "every retry of the send posts the wire the wallet signed, byte for byte" do
    http = HungHttp.new(hang: [])
    signed = sign(@built, @cosigner)

    outcome = through_real_client(http, pre_send_budget: 0.2, send_budget: 3) do |service|
      service.relay!(token: @ticket, signed_wire: signed, admin_id: ADMIN_ID)
    end

    assert_equal :send_unclear, outcome.state
    assert_operator http.sends.size, :>=, 2, "CONTROL: the gem retried the send"
    assert_equal [signed], http.sends.uniq
  end

  # The measured worst case under the production budget. Twelve seconds of
  # sleeping, so it runs only when asked:
  #   BRAKE_WORST_CASE=1 bin/rails test test/services/solana/operator_relay_test.rb -n /worst/
  test "worst case under the production budget: every step hangs" do
    skip "set BRAKE_WORST_CASE=1 to measure the production budget" unless ENV["BRAKE_WORST_CASE"]

    hang = RelayStubClient::Hang.new(60)
    @client.status = hang
    @client.simulation = hang
    @client.send_answer = hang
    signed = sign(@built, @cosigner)
    outcome, took = timed { @service.relay!(token: @ticket, signed_wire: signed, admin_id: ADMIN_ID) }

    puts format("\n[brake] worst case, every step hung: %.3fs (budget %ds)", took, Solana::OperatorRelay::TOTAL_BUDGET)
    assert_equal :send_unclear, outcome.state
    assert_equal [signed], @client.sent
    assert_operator took, :<, Solana::OperatorRelay::TOTAL_BUDGET + SLACK
  end

  # ── the status the page polls ────────────────────────────────────────────

  def status
    @service.status(token: @ticket, admin_id: ADMIN_ID)
  end

  def status_of(token)
    @service.status(token: token, admin_id: ADMIN_ID)
  end

  test "status: confirmed, failed with the chain's error, unconfirmed, unread" do
    @client.status = RelayStubClient::CONFIRMED
    assert_equal :confirmed, status.state

    @client.status = RelayStubClient::FAILED
    failed = status
    assert_equal :failed, failed.state
    assert_equal RelayStubClient::FAILED["err"], failed.err
    assert_match(/program error 6001/, failed.detail)

    @client.status = { "err" => nil, "confirmationStatus" => "processed" }
    assert_equal :sent_unconfirmed, status.state

    @client.status = nil
    assert_equal :sent_unconfirmed, status.state, "absent inside the blockhash window is not a verdict"

    @client.status = Solana::Client::RpcError.new("HTTP 503 from https://rpc.example/?api-key=SECRET-KEY-VALUE")
    unread = status
    assert_equal :status_unread, unread.state
    assert_no_match(/SECRET|rpc\.example/, unread.as_json.to_json)
  end

  # An error seen only at `processed` can sit on a fork that is dropped. The
  # panel says so and does not call the action failed: an operator told
  # "failed" builds it again.
  test "status: an error seen only at processed is FAILED (NOT FINAL), shown as unconfirmed" do
    @client.status = RelayStubClient::FAILED.merge("confirmationStatus" => "processed")
    @client.block_height = 9_999_999

    travel_to Time.current + Solana::OperatorRelay::LAPSE + 1.second do
      forked = status

      assert_equal :sent_unconfirmed, forked.state
      assert_match(/\AFAILED \(NOT FINAL\)\./, forked.message)
      assert_equal RelayStubClient::FAILED["err"], forked.err
      assert_match(/program error 6001/, forked.detail)
    end

    @client.status = RelayStubClient::FAILED.merge("confirmationStatus" => "finalized")
    assert_equal :failed, status.state
  end

  test "status: expired only when the chain's finalized height is past the ticket's last valid height" do
    token = ticket("pause", @built, @facts, ceiling: 1_000)
    @client.status = nil

    travel_to Time.current + Solana::OperatorRelay::LAPSE + 1.second do
      # The wall clock alone: height unread, below, and AT the last valid height.
      [nil, 999, 1_000].each do |height|
        @client.block_height = height
        assert_equal :sent_unconfirmed, status_of(token).state, "block height #{height.inspect}"
      end

      @client.block_height = 1_001
      assert_equal :expired, status_of(token).state
      heights = @client.calls.select { |call| call.first == :get_block_height }.map(&:last)
      assert_equal ["finalized"], heights.uniq, "the proof is the finalized height"

      # A ticket built while the height could not be read is never expired.
      assert_equal :sent_unconfirmed, status.state
    end

    # Past the last valid height but inside the five-minute floor: not expired.
    assert_equal :sent_unconfirmed, status_of(token).state
  end

  # The verdict carries the status it was judged on. The first read is absent,
  # the chain is past the ticket's ceiling, and the SECOND read shows the
  # action failed at finalized. The panel shows that read's error; it was read
  # off the first (nil) status and raised.
  test "status: a failure seen only on the second status read is FAILED, with the chain's error" do
    token = ticket("pause", @built, @facts, ceiling: 1_000)
    @client.block_height = 1_001

    travel_to Time.current + Solana::OperatorRelay::LAPSE + 1.second do
      @client.status_from_second_read(RelayStubClient::FAILED.merge("confirmationStatus" => "finalized"))
      failed = assert_nothing_raised { status_of(token) }

      assert_equal :failed, failed.state
      assert_equal RelayStubClient::FAILED["err"], failed.err
      assert_match(/program error 6001/, failed.detail)

      # At processed on the second read: not final, and the error still shows.
      @client.status_from_second_read(RelayStubClient::FAILED.merge("confirmationStatus" => "processed"))
      forked = status_of(token)
      assert_equal :sent_unconfirmed, forked.state
      assert_match(/\AFAILED \(NOT FINAL\)\./, forked.message)
      assert_equal RelayStubClient::FAILED["err"], forked.err
    end
  end

  test "status names the built transaction, and reads only" do
    assert_equal Solana::SignedRelay.built_signature(@built), status.signature
    assert_empty @client.sent
    assert_equal 0, @client.count(:simulate_transaction)
  end

  test "status refuses another operator's ticket" do
    error = assert_raises(Solana::OperatorRelay::Refused) { @service.status(token: @ticket, admin_id: ADMIN_ID + 1) }
    assert_equal "ticket_not_this_operator", error.reason
  end

  # ── no key ───────────────────────────────────────────────────────────────

  test "the relay and the status run with no key on the box" do
    signed = sign(@built, @cosigner)
    refuse_key = ->(*) { raise "the relay loaded a signing key" }

    Solana::Keypair.stub :admin, refuse_key do
      assert_equal :sent_unconfirmed, relay(signed).state
      assert_equal :sent_unconfirmed, status.state
    end
  end

  test "the relay's source names no key and no signing call" do
    source = File.read(Rails.root.join("app/services/solana/operator_relay.rb")).lines.reject { |line| line.strip.start_with?("#") }.join

    assert_no_match(/Keypair\.(admin|from_|load)|\.sign\b|sign_message|cosign_wire|add_signer|SOLANA_ADMIN_KEY/, source)
  end
end

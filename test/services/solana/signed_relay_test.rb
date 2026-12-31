require "test_helper"

# [unit] Solana::SignedRelay against a stubbed RPC: what it admits, what it
# refuses, and what it claims to know after a send.
#
# Every wire here is a real transaction, built by the real Solana::Vault and
# signed by keys the test holds. The refusals are signed by BOTH keys on
# purpose: a forged wire that fails only because its signature is bad proves
# the signature check, and says nothing about the instruction checks behind
# it. Signed correctly, each one is refused by the check that names it.
class Solana::SignedRelayTest < ActiveSupport::TestCase
  include RenameWires

  NAME = "relayname".freeze

  setup do
    @client = RelayStubClient.new
    @vault = Solana::Vault.new(client: @client)
    @relay = Solana::SignedRelay.new(client: @client)
    @admin = Solana::Keypair.admin
    @user, @wallet = wallet_user
    @built = @vault.build_set_username(@wallet.to_base58, NAME)[:serialized_tx]
    @built_message = Solana::WireMessage.parse_base64(@built)
    @program = Solana::Keypair.decode_base58(Solana::Config::PROGRAM_ID)
    @pin = {
      program_id: Solana::Config::PROGRAM_ID,
      data: @vault.set_username_instruction_data(NAME),
      leading_accounts: [@wallet.to_base58, @vault.user_account_pda(@wallet.to_base58).first]
    }
  end

  def verify(wire, encoding: :base58, signer: @wallet.to_base58, pin: @pin)
    @relay.verify!(wire, built_wire: @built, signer: signer, instruction: pin, encoding: encoding)
  end

  def refused(wire, **options)
    assert_raises(Solana::SignedRelay::Refused) { verify(wire, **options) }.reason
  end

  # The built set_username instruction, as Transaction#add_instruction takes it.
  def built_instruction(signers: [@wallet.to_base58])
    ix = @built_message.instructions.last
    {
      program_id: ix[:program_id],
      accounts: ix[:accounts].map do |key|
        { pubkey: key, is_signer: signers.include?(Solana::Keypair.encode_base58(key)), is_writable: true }
      end,
      data: ix[:data]
    }
  end

  def blockhash
    @built_message.recent_blockhash_base58
  end

  def budget(tx)
    @built_message.instructions.first(2).each { |ix| tx.add_instruction(program_id: ix[:program_id], accounts: [], data: ix[:data]) }
  end

  # ── what it admits ───────────────────────────────────────────────────────

  test "admits the wire the server built once the wallet has signed it" do
    message = verify(wallet_sign(@built, @wallet))

    assert_equal Solana::SignedRelay.built_signature(@built), message.signature,
                 "the transaction's id is the fee payer's signature, known when the wire was built"
    assert_equal [@admin.public_key_bytes.b, @wallet.public_key_bytes.b], message.signer_keys
  end

  test "admits the same wire in base64" do
    base64 = Base64.strict_encode64(Solana::Keypair.decode_base58(wallet_sign(@built, @wallet)))
    assert verify(base64, encoding: :base64)
  end

  # ── what it refuses ──────────────────────────────────────────────────────

  test "refuses a wire the wallet has not signed: it cannot fill a slot" do
    assert_equal "signature_missing", refused(@built, encoding: :base64)
  end

  test "refuses a wire whose wallet signature is forged" do
    bytes = Solana::Keypair.decode_base58(wallet_sign(@built, @wallet)).b
    bytes[1 + 64, 64] = SecureRandom.random_bytes(64) # slot 1, after the one-byte count and slot 0
    assert_equal "signature_invalid", refused(Solana::Keypair.encode_base58(bytes))
  end

  test "refuses an extra instruction, even one both keys signed" do
    wire = signed_wire(payer: @admin, wallet: @wallet, blockhash: blockhash) do |tx|
      budget(tx)
      tx.add_instruction(**built_instruction)
      # System transfer (instruction 2): the fee payer's SOL to the wallet.
      tx.add_instruction(program_id: Solana::Transaction::SYSTEM_PROGRAM_ID,
                         accounts: [{ pubkey: @admin.public_key_bytes, is_signer: true, is_writable: true },
                                    { pubkey: @wallet.public_key_bytes, is_signer: false, is_writable: true }],
                         data: [2].pack("L<") + [1_000_000].pack("Q<"))
    end
    assert_equal "unexpected_instruction", refused(wire)
  end

  test "refuses a different instruction on the same program" do
    wire = signed_wire(payer: @admin, wallet: @wallet, blockhash: blockhash) do |tx|
      budget(tx)
      tx.add_instruction(**built_instruction.merge(data: Solana::Transaction.anchor_discriminator("close_user_account") + ("\x00" * 64)))
    end
    assert_equal "instruction_data_mismatch", refused(wire)
  end

  test "refuses a rename to another name" do
    wire = signed_wire(payer: @admin, wallet: @wallet, blockhash: blockhash) do |tx|
      budget(tx)
      tx.add_instruction(**built_instruction.merge(data: @vault.set_username_instruction_data("othername")))
    end
    assert_equal "instruction_data_mismatch", refused(wire)
  end

  test "refuses the same call on another program" do
    wire = signed_wire(payer: @admin, wallet: @wallet, blockhash: blockhash) do |tx|
      budget(tx)
      tx.add_instruction(**built_instruction.merge(program_id: Solana::Keypair.generate.public_key_bytes))
    end
    assert_equal "unexpected_instruction", refused(wire)
  end

  test "refuses a transaction for another user's account" do
    other = Solana::Keypair.generate
    theirs = @vault.build_set_username(other.to_base58, NAME)[:serialized_tx]

    # Their own valid, fully signed rename, presented by this user.
    assert_equal "signer_set_mismatch", refused(wallet_sign(theirs, other))
  end

  test "refuses when the built wire names another user, whatever was signed" do
    other = Solana::Keypair.generate
    assert_equal "built_wire_signer_mismatch", refused(wallet_sign(@built, @wallet), signer: other.to_base58)
  end

  test "the pin refuses a built wire that is not this user's rename" do
    # The second, independent source: facts about the signed-in user. A stored
    # wire that named another account would pass the comparison with itself.
    other = Solana::Keypair.generate
    pin = @pin.merge(leading_accounts: [@wallet.to_base58, @vault.user_account_pda(other.to_base58).first])
    assert_equal "wrong_accounts", refused(wallet_sign(@built, @wallet), pin: pin)

    pin = @pin.merge(data: @vault.set_username_instruction_data("othername"))
    assert_equal "wrong_instruction", refused(wallet_sign(@built, @wallet), pin: pin)
  end

  test "refuses a wire that makes the wallet the fee payer" do
    wire = signed_wire(payer: @wallet, wallet: nil, blockhash: blockhash) do |tx|
      budget(tx)
      tx.add_instruction(**built_instruction)
    end
    assert_equal "fee_payer_mismatch", refused(wire)
  end

  test "refuses the built instructions on another blockhash" do
    wire = signed_wire(payer: @admin, wallet: @wallet, blockhash: Solana::Keypair.generate.to_base58) do |tx|
      budget(tx)
      tx.add_instruction(**built_instruction)
    end
    assert_equal "blockhash_mismatch", refused(wire)
  end

  test "refuses a Lighthouse memory write beside the rename" do
    wire = signed_wire(payer: @admin, wallet: @wallet, blockhash: blockhash) do |tx|
      budget(tx)
      tx.add_instruction(**built_instruction)
      tx.add_instruction(program_id: Solana::Cosign::LIGHTHOUSE_PROGRAM_ID,
                         accounts: [{ pubkey: @admin.public_key_bytes, is_signer: true, is_writable: true }],
                         data: "\x00\x01".b)
    end
    assert_equal "lighthouse_memory_write", refused(wire)
  end

  test "refuses bytes that are not a transaction, and a versioned message" do
    assert_equal "unparseable_wire", refused("not-a-wire")
    assert_equal "unparseable_wire", refused("")

    versioned = Solana::Keypair.decode_base58(wallet_sign(@built, @wallet)).b
    versioned.setbyte(1 + 128, 0x80) # the first message byte, after two signature slots
    assert_equal "unparseable_wire", refused(Solana::Keypair.encode_base58(versioned))
  end

  # ── simulate ─────────────────────────────────────────────────────────────

  test "simulate passes a wire the program accepts" do
    assert @relay.simulate!(@built)
    assert_equal 0, @client.count(:send_transaction), "a simulation sends nothing"
  end

  test "simulate raises SimulationRefused with the program's error" do
    @client.simulation = { "err" => { "InstructionError" => [2, { "Custom" => 6012 }] }, "logs" => [] }
    error = assert_raises(Solana::SignedRelay::SimulationRefused) { @relay.simulate!(@built) }
    assert_equal({ "InstructionError" => [2, { "Custom" => 6012 }] }, error.err)
  end

  test "a simulation that cannot run is unavailable, not a refusal, and carries no URL" do
    @client.simulation = Solana::Client::RpcError.new("HTTP 429 from https://rpc.example.test/?api-key=SECRETKEY123")
    error = assert_raises(Solana::SignedRelay::SimulationUnavailable) { @relay.simulate!(@built) }
    refute_includes error.message, "SECRETKEY123"

    @client.simulation = nil
    assert_raises(Solana::SignedRelay::SimulationUnavailable) { @relay.simulate!(@built) }
  end

  # ── broadcast ────────────────────────────────────────────────────────────

  def broadcast
    wire = Base64.strict_encode64(Solana::Keypair.decode_base58(wallet_sign(@built, @wallet)))
    @relay.broadcast(wire, signature: Solana::SignedRelay.built_signature(@built))
  end

  test "success: the node takes the wire and names the signature we derived" do
    result = broadcast

    assert_equal :sent, result.state
    assert result.accepted?
    assert_equal Solana::SignedRelay.built_signature(@built), result.signature
    assert_equal 1, @client.count(:send_transaction)
  end

  test "already processed is accepted: the same signature cannot land twice" do
    @client.send_answer = Solana::Client::RpcError.new("Transaction simulation failed: This transaction has already been processed")
    result = broadcast

    assert_equal :already_processed, result.state
    assert result.accepted?
  end

  test "an expired blockhash is reported as expired, and not as proof nothing was sent" do
    @client.send_answer = Solana::Client::RpcError.new("Transaction simulation failed: Blockhash not found")
    result = broadcast

    assert_equal :expired, result.state
    refute result.accepted?
  end

  test "a refusal from the node is uncertain" do
    @client.send_answer = Solana::Client::RpcError.new("Transaction simulation failed: custom program error: 0x1771")
    assert_equal :uncertain, broadcast.state
  end

  test "a timeout is uncertain: the wire may be on its way" do
    @client.send_answer = Net::ReadTimeout.new("Net::ReadTimeout")
    result = broadcast

    assert_equal :uncertain, result.state
    assert result.signature.present?, "the caller keeps the signature to ask the chain with"
  end

  test "a node that answers a different signature is uncertain" do
    @client.send_answer = Solana::Keypair.encode_base58(SecureRandom.random_bytes(64))
    assert_equal :uncertain, broadcast.state
  end

  test "a keyed provider URL in an error reaches neither the result nor the log" do
    @client.send_answer = Solana::Client::RpcError.new("HTTP 503 from https://mainnet.rpc.example.test/?api-key=SECRETKEY123")
    log = StringIO.new
    original = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)
    begin
      result = broadcast
      refute_includes result.to_h.inspect, "SECRETKEY123"
    ensure
      Rails.logger = original
    end

    assert_includes log.string, "[relay] send"
    refute_includes log.string, "SECRETKEY123"
  end

  # ── status ───────────────────────────────────────────────────────────────

  test "read_status tells an absent signature from a read that failed" do
    assert_equal [true, nil], @relay.read_status("sig")

    @client.status = RelayStubClient::CONFIRMED
    assert_equal [true, RelayStubClient::CONFIRMED], @relay.read_status("sig")

    @client.status = Net::ReadTimeout.new
    assert_equal [false, nil], @relay.read_status("sig"), "a failed read is no answer, never 'absent'"
  end

  test "it holds no key: the relay never asks for a keypair" do
    source = Rails.root.join("app/services/solana/signed_relay.rb").read.lines.reject { |line| line.strip.start_with?("#") }.join
    refute_match(/Keypair\.admin|\.sign\(|cosign_wire|from_base58|solana_keypair/, source)
  end
end

# The Solana RPC surface the wallet relay needs (Solana::SignedRelay,
# Usernames::Rename, the Phantom cash-out), with no network and no key.
#
# Each answer is settable, and every call is recorded, so a test can assert
# both what the relay concluded and what it sent. An answer set to an
# Exception is raised, which is how a refusal, a timeout and a dead node are
# played.
class RelayStubClient
  attr_reader :calls
  attr_accessor :simulation, :send_answer, :status, :transaction, :account_info, :block_height

  def initialize
    @calls = []
    @block_height = nil         # getBlockHeight: nil raises, as an unreachable node does
    @blockhash = Solana::Keypair.generate.to_base58
    @simulation = { "err" => nil, "logs" => [] }
    @send_answer = :echo        # the node answers the wire's own signature
    @status = nil               # getSignatureStatuses value[0]
    @transaction = :verified    # getTransaction: the stub shape TxVerifier admits in test
    @account_info = nil
  end

  def sent
    calls.select { |name, _| name == :send_transaction }.map(&:last)
  end

  def count(name)
    calls.count { |call, _| call == name }
  end

  def get_latest_blockhash(**_options)
    @blockhash
  end

  def latest_blockhash(commitment: "confirmed")
    Solana::Client::LatestBlockhash.new(blockhash: @blockhash, last_valid_block_height: 1_000_000,
                                        slot: nil, commitment: commitment)
  end

  def get_account_info(pubkey, **_options)
    calls << [:get_account_info, pubkey]
    answer(@account_info)
  end

  def simulate_transaction(wire, **_options)
    calls << [:simulate_transaction, wire]
    answer(@simulation)
  end

  def send_transaction(wire, **_options)
    calls << [:send_transaction, wire]
    value = answer(@send_answer)
    value == :echo ? Solana::WireMessage.parse_base64(wire).signature : value
  end

  # `status` may be a callable taking the number of status reads made so far,
  # this one included, so a test can answer the first read one way and the
  # second another (#status_from_second_read).
  def confirm_transaction(signature, **_options)
    calls << [:confirm_transaction, signature]
    value = @status.respond_to?(:call) ? @status.call(count(:confirm_transaction)) : @status
    { "value" => [answer(value)] }
  end

  # The next status read answers nil and every read after it answers `late`:
  # what a caller sees when the transaction shows up between its first read
  # and the re-read the death proof makes.
  def status_from_second_read(late)
    first = count(:confirm_transaction) + 1
    @status = ->(read) { read > first ? late : nil }
  end

  # The cluster's block height at the commitment asked for. A Hash answers per
  # commitment ({ "confirmed" => 100, "finalized" => 90 }). Unset, it raises:
  # a test that never seeded a height can never be told a wire is dead.
  def get_block_height(commitment: "confirmed", **_options)
    calls << [:get_block_height, commitment]
    value = @block_height.is_a?(Hash) ? @block_height[commitment] : @block_height
    raise Solana::Client::RpcError, "simulated getBlockHeight failure" if value.nil?

    answer(value)
  end

  def get_transaction(signature, **_options)
    calls << [:get_transaction, signature]
    value = answer(@transaction)
    value == :verified ? { "meta" => { "err" => nil }, "slot" => 1, "transaction" => {} } : value
  end

  CONFIRMED = { "err" => nil, "confirmationStatus" => "confirmed" }.freeze
  FAILED = { "err" => { "InstructionError" => [2, { "Custom" => 6001 }] }, "confirmationStatus" => "confirmed" }.freeze

  # An answer that never comes: the call sleeps for `seconds`, as a call does
  # against a provider that accepts the request and does not answer, and then
  # fails as a read timeout does. A caller with a wall-clock bound is cut off
  # long before.
  Hang = Struct.new(:seconds)
  HANG = Hang.new(5).freeze

  private

  def answer(value)
    raise value if value.is_a?(Exception)
    return value unless value.is_a?(Hang)

    sleep value.seconds
    raise Solana::Client::RpcError, "Network error: Net::ReadTimeout"
  end
end

# Real rename wires, built by the real Solana::Vault against a RelayStubClient
# and signed by a wallet key the test holds. No stand-in bytes: the relay's
# checks read a wire, so only a wire can exercise them.
module RenameWires
  # A user who signs for themselves, with a key the test can sign with.
  def wallet_user(email: "relay-#{SecureRandom.hex(3)}@mcritchie.studio")
    wallet = Solana::Keypair.generate
    user = User.create!(email: email)
    user.update_columns(web3_solana_address: wallet.to_base58, contest_entered: true)
    [user, wallet]
  end

  # The wallet's half: fill `wallet`'s slot of a built wire. Base58, the form
  # SolanaStudio.walletOps hands `complete`.
  def wallet_sign(built_wire_base64, wallet)
    bytes = Solana::Transaction.cosign_wire(Base64.strict_decode64(built_wire_base64), signer: wallet, require_complete: true)
    Solana::Keypair.encode_base58(bytes)
  end

  # A fully signed transaction that is NOT the built one: same shape, built by
  # the caller's block. `payer` and `wallet` both sign it.
  def signed_wire(payer:, wallet:, blockhash:, &block)
    tx = Solana::Transaction.new
    tx.set_recent_blockhash(blockhash)
    tx.add_signer(payer)
    tx.add_signer(wallet) unless wallet.nil? || wallet.to_base58 == payer.to_base58
    block.call(tx)
    Solana::Keypair.encode_base58(tx.serialize)
  end
end

module RenameWires
  # The getTransaction answer ("json" encoding) for a wire, as a node would
  # give it once the wire landed. Lets a test put a REAL landed transaction in
  # front of Solana::TxVerifier, whose checks a bare stub shape skips.
  def landed_transaction(wire_base64, err: nil)
    message = Solana::WireMessage.parse_base64(wire_base64)
    {
      "meta" => { "err" => err },
      "slot" => 1,
      "transaction" => {
        "message" => {
          "accountKeys" => message.account_keys.map { |key| Solana::Keypair.encode_base58(key) },
          "header" => {
            "numRequiredSignatures" => message.num_required_signatures,
            "numReadonlySignedAccounts" => message.num_readonly_signed,
            "numReadonlyUnsignedAccounts" => message.num_readonly_unsigned
          },
          "instructions" => message.instructions.map do |ix|
            { "programIdIndex" => ix[:program_id_index], "accounts" => ix[:account_indices],
              "data" => Solana::Keypair.encode_base58(ix[:data]) }
          end
        }
      }
    }
  end
end

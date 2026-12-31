require "test_helper"

# The durable-nonce proof in PendingTransaction#send_expiry_proof, driven
# through #reconcile_broadcast!. A nonce wire has no last valid block height:
# it is dead only when its nonce account, read at finalized and owned by the
# System Program, holds a value other than the one the wire was built on.
# Adopted from the reviewer's probe (send-verdict-needs-confirmed).
# Stubbed RPC only. No key, no cluster.
class PendingTransactionNonceProofTest < ActiveSupport::TestCase
  NONCE_ACCOUNT = "NonceAccountPubkey1111111111111111111111111".freeze
  SYSTEM_PROGRAM = "11111111111111111111111111111111".freeze
  OTHER_PROGRAM = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA".freeze

  class NonceChain
    attr_reader :account_reads, :status_reads, :height_reads
    attr_accessor :account_raises

    def initialize(nonce_bytes:, statuses: [], state: 1, account_present: true, owner: SYSTEM_PROGRAM)
      @nonce_bytes = nonce_bytes
      @statuses = statuses
      @state = state
      @account_present = account_present
      @owner = owner
      @account_reads = []
      @status_reads = 0
      @height_reads = []
    end

    def client = self

    def get_account_info(pubkey, commitment: nil, **_opts)
      @account_reads << [pubkey, commitment, @status_reads]
      raise Solana::Client::RpcError, "simulated getAccountInfo failure" if account_raises
      return { "value" => nil } unless @account_present

      data = [0, @state].pack("VV") + ("\x01" * 32).b + @nonce_bytes + [5000].pack("Q<")
      { "value" => { "data" => [Base64.strict_encode64(data), "base64"], "owner" => @owner }.compact }
    end

    # Answers the nth seeded status on the nth read; the last one repeats.
    def confirm_transaction(_signature)
      @status_reads += 1
      { "value" => [@statuses[[@status_reads - 1, @statuses.size - 1].min]] }
    end

    def get_block_height(commitment: "confirmed")
      @height_reads << commitment
      9_999_999
    end
  end

  BUILT_ON = ("\x07" * 32).b
  MOVED_ON = ("\x09" * 32).b

  def b58(bytes) = Solana::Keypair.encode_base58(bytes)

  def nonce_row(signature, key: "console_nonce", age: 1.hour)
    meta = { settlements: [] }
    meta[key] = key == "console_nonce" ? { "pubkey" => NONCE_ACCOUNT, "value" => b58(BUILT_ON) }
                                        : { "account" => NONCE_ACCOUNT, "value" => b58(BUILT_ON) }
    tx = PendingTransaction.create!(tx_type: "settle_contest", serialized_tx: "WIRE", status: "pending",
                                    initiator_address: "init", metadata: meta.to_json)
    tx.claim_for_broadcast!(signature, last_valid_block_height: 1_000)
    tx.update_columns(broadcast_at: age.ago)
    tx
  end

  LANDED = { "err" => nil, "confirmationStatus" => "finalized" }.freeze
  FAILED = { "err" => { "InstructionError" => [1, { "Custom" => 6000 }] }, "confirmationStatus" => "finalized" }.freeze

  %w[console_nonce durable_nonce].each do |key|
    test "#{key}: nonce UNCHANGED is not dead, however old and whatever the block height" do
      tx = nonce_row("SIG_HELD_#{key}", key: key)
      chain = NonceChain.new(nonce_bytes: BUILT_ON, statuses: [nil])

      assert_equal :ambiguous, tx.reconcile_broadcast!(nil, vault: chain)
      assert_equal ["submitted", "SIG_HELD_#{key}"], [tx.reload.status, tx.tx_signature]
      assert_equal [[NONCE_ACCOUNT, "finalized", 0]], chain.account_reads, "the nonce is read at finalized"
      assert_empty chain.height_reads, "a nonce wire reads no block height"
    end

    test "#{key}: nonce advanced because THIS wire landed reads landed, never never_landed" do
      tx = nonce_row("SIG_SPENT_IT_#{key}", key: key)
      chain = NonceChain.new(nonce_bytes: MOVED_ON, statuses: [LANDED])

      assert_equal :landed, tx.reconcile_broadcast!(nil, vault: chain)
      assert_equal "submitted", tx.reload.status, "a landed row is never rewound"
      assert_equal 1, chain.status_reads, "the status is read again AFTER the nonce read"
      assert_equal 0, chain.account_reads.first.last, "and the nonce was read before that status read"
    end

    test "#{key}: nonce advanced by another transaction and still no status is never_landed" do
      tx = nonce_row("SIG_VOIDED_#{key}", key: key)
      chain = NonceChain.new(nonce_bytes: MOVED_ON, statuses: [nil])

      assert_equal :never_landed, tx.reconcile_broadcast!(nil, vault: chain)
      assert tx.reload.pending?
    end

    test "#{key}: nonce advanced inside the five-minute floor is still ambiguous" do
      tx = nonce_row("SIG_YOUNG_#{key}", key: key, age: 1.minute)
      chain = NonceChain.new(nonce_bytes: MOVED_ON, statuses: [nil])

      assert_equal :ambiguous, tx.reconcile_broadcast!(nil, vault: chain)
      assert_equal "submitted", tx.reload.status
    end

    test "#{key}: an unreadable, absent or uninitialized nonce account proves nothing" do
      raising = NonceChain.new(nonce_bytes: MOVED_ON, statuses: [nil])
      raising.account_raises = true
      absent = NonceChain.new(nonce_bytes: MOVED_ON, statuses: [nil], account_present: false)
      uninitialized = NonceChain.new(nonce_bytes: MOVED_ON, statuses: [nil], state: 0)

      { raising: raising, absent: absent, uninitialized: uninitialized }.each do |label, chain|
        tx = nonce_row("SIG_UNREAD_#{key}_#{label}", key: key)
        assert_equal :ambiguous, tx.reconcile_broadcast!(nil, vault: chain), label.to_s
        assert_equal "submitted", tx.reload.status, label.to_s
      end
    end

    # Only the System Program writes a nonce account. Bytes that parse as an
    # initialized nonce with a different value, under another owner or under
    # no named owner, are not a death proof: the row keeps its claim.
    test "#{key}: a nonce account the System Program does not own proves nothing" do
      { other_owner: OTHER_PROGRAM, no_owner: nil }.each do |label, owner|
        tx = nonce_row("SIG_OWNER_#{key}_#{label}", key: key)
        chain = NonceChain.new(nonce_bytes: MOVED_ON, statuses: [nil], owner: owner)

        assert_equal :ambiguous, tx.reconcile_broadcast!(nil, vault: chain), label.to_s
        assert_equal ["submitted", "SIG_OWNER_#{key}_#{label}"], [tx.reload.status, tx.tx_signature], label.to_s
        assert_equal 0, chain.status_reads, "#{label}: no proof, so the status is not read again"
      end
    end
  end

  # The first read is absent, the nonce has moved, and the re-read shows this
  # wire FAILED at finalized (a failed run advances the nonce). The verdict is
  # judged on the SECOND read, and so is the error it reports: this raised
  # NoMethodError on the nil first status before the judgment carried its own.
  test "nonce advanced by a FAILED run of this wire seen only on the re-read: verdict failed, and the row is rewound" do
    tx = nonce_row("SIG_FAILED_LATE")
    chain = NonceChain.new(nonce_bytes: MOVED_ON, statuses: [FAILED])

    verdict = tx.reconcile_broadcast!(nil, vault: chain)

    assert_equal :failed, verdict
    assert tx.reload.pending?
    assert_nil tx.tx_signature
    assert_equal FAILED, tx.broadcast_judgment.status, "the judgment carries the status it was judged on"
    assert_equal FAILED["err"], tx.broadcast_judgment.err
  end
end

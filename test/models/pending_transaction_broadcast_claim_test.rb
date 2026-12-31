require "test_helper"

# PendingTransaction's broadcast seam — the claim-and-stamp, the rewind, and the
# four-way reconciliation.
#
# ── WHY A CLAIM EXISTS AT ALL ─────────────────────────────────────────────────
#
# A broadcast is a state READ, a simulation, a send, and then a verification
# costing one RPC call per claimed signer. `raise unless @tx.pending?` is a
# read, not a claim: two concurrent requests both pass it and both put a wire on
# the chain. Each rebuild mints fresh bytes, so the two wires carry different
# blockhashes and different signatures — two settlements land and only one is
# ever reconciled.
#
# ── AND WHY THE SIGNATURE IS PART OF THE CLAIM ───────────────────────────────
#
# A transaction's signature is the first 64 bytes of its own signed wire, so the
# server holds it before it sends. Writing it in the SAME statement that takes
# the claim is what keeps a failed broadcast recoverable: the row always names
# its transaction, so the chain can be asked what became of it. The earlier
# design stamped from the RPC's reply, so any failure that ate the reply left a
# claimed row with no signature and no door out of it.
class PendingTransactionBroadcastClaimTest < ActiveSupport::TestCase
  def ptx
    PendingTransaction.create!(
      tx_type: "settle_contest", serialized_tx: "WIRE", status: "pending",
      initiator_address: "init", metadata: { settlements: [] }.to_json
    )
  end

  def landed_status    = { "err" => nil, "confirmationStatus" => "confirmed" }
  def failed_status    = { "err" => { "InstructionError" => [0, "Custom"] }, "confirmationStatus" => "confirmed" }

  # THE REGRESSION for the concurrency half. Two objects over ONE row is how a
  # double-click reaches the controller; the database, not Ruby, decides.
  test "only one caller can claim a row for broadcast" do
    tx = ptx
    rival = PendingTransaction.find(tx.id)

    assert tx.claim_for_broadcast!("SIG_A"), "the first caller wins the right to broadcast"
    assert_not rival.claim_for_broadcast!("SIG_B"), "the second caller must lose it"
    assert_equal "submitted", rival.status, "and must see the state the row is ACTUALLY in"
    assert_equal "SIG_A", rival.tx_signature, "the winner's signature is the one on the row"
  end

  # THE PROPERTY THE WHOLE FIX RESTS ON. A claimed row always names its
  # transaction, so there is always something to ask the chain about.
  test "a claim records the signature and the anchor in the same statement" do
    tx = ptx
    freeze_time do
      assert tx.claim_for_broadcast!("SIG_ABOUT_TO_GO_OUT")

      assert_equal "submitted", tx.status
      assert_equal "SIG_ABOUT_TO_GO_OUT", tx.tx_signature
      assert_equal Time.current, tx.broadcast_at, "broadcast_at anchors the never-landed verdict"
    end
    assert_not tx.awaiting_reconciliation?,
               "a claim can no longer produce the signature-less state at all"
    assert tx.awaiting_broadcast_verdict?
  end

  test "a claim refuses to take the row without naming a signature" do
    tx = ptx
    assert_raises(ArgumentError) { tx.claim_for_broadcast!(nil) }
    assert tx.reload.pending?, "a refused claim leaves the row alone"
  end

  test "a rewind after a provably un-sent failure makes the row claimable again" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_NEVER_SENT")

    assert tx.rewind_broadcast!("SIG_NEVER_SENT")
    assert tx.pending?, "a transaction that never left the server stays retryable"
    assert_nil tx.tx_signature, "and carries no dead signature into the next attempt"
    assert_nil tx.broadcast_at, "nor a stale anchor that would age the next send"
    assert tx.claim_for_broadcast!("SIG_SECOND_ATTEMPT")
  end

  # THE SECOND LINE. A rewind names the signature it is clearing, so it can
  # never act on a row that has moved on since the caller read it.
  test "a rewind cannot clear a signature it did not name" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_THAT_LANDED")

    assert_not tx.rewind_broadcast!("SOME_OTHER_SIG")

    assert_equal "SIG_THAT_LANDED", tx.reload.tx_signature
    assert_equal "submitted", tx.status
    assert_not tx.pending?, "a landed transaction must never become re-broadcastable"
  end

  # ── THE FOUR-WAY VERDICT ───────────────────────────────────────────────────
  #
  # This is the door that replaces reading an exception. Its :ambiguous branch
  # is the one that matters: a rewind there is a double-send.

  test "reconcile leaves a landed row for the caller to verify" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_LANDED")

    assert_equal :landed, tx.reconcile_broadcast!(landed_status)
    assert_equal "submitted", tx.reload.status, "reconcile must not confirm without the signer set"
    assert_equal "SIG_LANDED", tx.tx_signature
  end

  # THE CASE #confirm CANNOT RECORD. Solana::TxVerifier refuses anything
  # carrying meta.err, so a transaction that landed and FAILED has no other way
  # back — before this it was a Rails console.
  test "reconcile rewinds a transaction that landed and failed" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_FAILED")

    assert_equal :failed, tx.reconcile_broadcast!(failed_status)
    assert tx.reload.pending?, "the treasury did not move, so the row can be rebuilt"
    assert_nil tx.tx_signature
  end

  # A chain that answers a block height and has no status for any signature.
  # nil makes the height read fail.
  def chain(block_height:, statuses: {})
    SettlementScenario::Chain.new(statuses: statuses, block_height: block_height)
  end

  test "reconcile rewinds a transaction the chain never saw, once the chain is past its last valid block height" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_DEAD", last_valid_block_height: 1_000)
    tx.update_columns(broadcast_at: (OnchainSendVerdict::BLOCKHASH_LAPSE + 1.minute).ago)

    vault = chain(block_height: 1_001)
    assert_equal :never_landed, tx.reconcile_broadcast!(nil, vault: vault)
    assert_equal ["finalized"], vault.client.block_height_calls, "the proof is the finalized height"
    assert_equal ["SIG_DEAD"], vault.client.status_calls, "and the status is read again after it"
    assert tx.reload.pending?
    assert_nil tx.tx_signature
    assert_nil tx.last_valid_block_height, "a rewound row carries no ceiling into its next wire"
  end

  # THE WALL CLOCK IS NOT THE PROOF. Five minutes of silence on a slow or
  # halted cluster is a transaction that can still land.
  test "reconcile does NOT rewind on the clock alone: height unread, at the ceiling, or no ceiling recorded" do
    [[1_000, nil], [1_000, 1_000], [1_000, 999]].each do |ceiling, height|
      tx = ptx
      tx.claim_for_broadcast!("SIG_SILENT_#{height.inspect}", last_valid_block_height: ceiling)
      tx.update_columns(broadcast_at: 1.hour.ago)

      assert_equal :ambiguous, tx.reconcile_broadcast!(nil, vault: chain(block_height: height)), "height #{height.inspect}"
      assert_equal "submitted", tx.reload.status
    end
  end

  test "a row claimed with no ceiling is given one by its first reconcile, and is not rewound by it" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_LEGACY")
    tx.update_columns(broadcast_at: 1.hour.ago)

    assert_equal :ambiguous, tx.reconcile_broadcast!(nil, vault: chain(block_height: 5_000))
    ceiling = 5_000 + OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS + OnchainSendVerdict::BLOCKHASH_CEILING_MARGIN
    assert_equal ceiling, tx.reload.last_valid_block_height
    assert_equal "submitted", tx.status

    assert_equal :never_landed, tx.reconcile_broadcast!(nil, vault: chain(block_height: ceiling + 1))
  end

  test "a landing seen only by the second status read is landed, not never_landed" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_LATE", last_valid_block_height: 1_000)
    tx.update_columns(broadcast_at: 1.hour.ago)

    late = { "SIG_LATE" => ->(_read) { landed_status } }
    assert_equal :landed, tx.reconcile_broadcast!(nil, vault: chain(block_height: 1_001, statuses: late))
    assert_equal "submitted", tx.reload.status
  end

  test "reconcile does not rewind on an error seen only at processed" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_FORKED", last_valid_block_height: 1_000)
    tx.update_columns(broadcast_at: 1.hour.ago)

    forked = failed_status.merge("confirmationStatus" => "processed")
    assert_equal :ambiguous, tx.reconcile_broadcast!(forked, vault: chain(block_height: 9_999))
    assert_equal ["submitted", "SIG_FORKED"], [tx.reload.status, tx.tx_signature]
  end

  # ── A NONCE WIRE IS BOUNDED BY ITS NONCE, NOT BY A BLOCK HEIGHT ──────────

  def nonce_row(signature)
    tx = ptx
    tx.update!(metadata: tx.parsed_metadata.merge("console_nonce" => { "pubkey" => "NoncePubkey111", "value" => "BuiltOnThisValue" }).to_json)
    tx.claim_for_broadcast!(signature, last_valid_block_height: 1_000)
    tx.update_columns(broadcast_at: 1.hour.ago)
    tx
  end

  test "a nonce wire is never called dead by a block height" do
    tx = nonce_row("SIG_NONCE")

    assert_nil tx.send_last_valid_block_height
    assert_equal :ambiguous, tx.send_verdict(nil, block_height: 9_999_999)
    # The nonce account cannot be read on this chain: nothing is proved.
    assert_equal :ambiguous, tx.reconcile_broadcast!(nil, vault: chain(block_height: 9_999_999))
    assert_equal "submitted", tx.reload.status
  end

  test "a nonce wire is dead once the caller has proved its nonce moved on, and only past the floor" do
    tx = nonce_row("SIG_NONCE_SPENT")

    assert_equal :never_landed, tx.reconcile_broadcast!(nil, nonce_advanced: true)
    assert tx.reload.pending?

    fresh = nonce_row("SIG_NONCE_FRESH")
    fresh.update_columns(broadcast_at: 1.minute.ago)
    assert_equal :ambiguous, fresh.reconcile_broadcast!(nil, nonce_advanced: true)
    assert_equal "submitted", fresh.reload.status
  end

  # THE TRAP THE VERDICT EXISTS TO CLOSE. "No row" is NOT "never landed" — an
  # absent status also means in-flight and not-yet-indexed, and it means that
  # for the whole blockhash window. Rewinding here double-sends the treasury.
  test "reconcile changes NOTHING while the transaction can still land" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_IN_FLIGHT")

    assert_equal :ambiguous, tx.reconcile_broadcast!(nil)

    assert_equal "submitted", tx.reload.status, "an unresolved row must stay claimed"
    assert_equal "SIG_IN_FLIGHT", tx.tx_signature
    assert_not tx.pending?, "and must not become rebuildable"
  end

  # A row with no anchor is AMBIGUOUS, never verified-dead — the legacy rows
  # claimed before broadcast_at existed must not be rewound on a missing status.
  test "reconcile refuses to call an unanchored row dead" do
    tx = ptx
    tx.claim_for_broadcast!("SIG_NO_ANCHOR")
    tx.update_columns(broadcast_at: nil)

    assert_equal :ambiguous, tx.reconcile_broadcast!(nil)
    assert_equal "submitted", tx.reload.status
  end

  # LEGACY ONLY. Rows claimed by the older code carry no signature and no handle
  # to ask the chain with; they are still reconciled by hand through #confirm.
  test "awaiting_reconciliation? still names a legacy claimed row whose answer was lost" do
    tx = ptx
    assert_not tx.awaiting_reconciliation?, "an unclaimed row is not stranded"

    tx.update_columns(status: "submitted", tx_signature: nil)
    assert tx.awaiting_reconciliation?, "claimed, no signature — the wire may be on chain"
    assert_not tx.awaiting_broadcast_verdict?, "and it has nothing to reconcile WITH"
  end

  # ── FINDING A CLAIMED ROW, NOT JUST RECOGNISING ONE ──────────────────────
  #
  # `#awaiting_broadcast_verdict?` and `#awaiting_reconciliation?` answer for a
  # row already in hand. A console that must FIND the row had no scope to reach
  # for but `.pending`, which excludes exactly these rows — so /admin/authorities
  # rendered its planner while a claimed eviction sat in the table unseen, and
  # the only remedy left was a Rails console
  # (/tasks/stranded-eviction-has-no-door).

  test "the submitted scope finds a claimed row that .pending cannot" do
    claimed = ptx
    claimed.claim_for_broadcast!("SIG_CLAIMED")
    armed = ptx

    assert_includes PendingTransaction.submitted, claimed
    assert_not_includes PendingTransaction.pending, claimed,
                        "the scope that hid the row must still exclude it — " \
                        "otherwise this scope is solving nothing"
    assert_includes PendingTransaction.pending, armed
    assert_not_includes PendingTransaction.submitted, armed
  end

  test "submitted? is the union of the two claimed states, both of which must surface" do
    modern = ptx
    modern.claim_for_broadcast!("SIG_MODERN")
    assert modern.submitted?
    assert modern.awaiting_broadcast_verdict?, "it names its transaction, so the chain can be asked"

    # The legacy shape: claimed by the older code, which stamped the signature
    # from the RPC's reply and so left nothing behind when that reply was lost.
    legacy = ptx
    legacy.claim_for_broadcast!("SIG_LEGACY")
    legacy.update_columns(tx_signature: nil)
    legacy.reload
    assert legacy.submitted?, "a row with no handle to the chain is the one that must NOT be dropped"
    assert legacy.awaiting_reconciliation?
    assert_not legacy.awaiting_broadcast_verdict?

    # Neither is pending, which is why a `.pending` console lost both.
    assert_not modern.pending?
    assert_not legacy.pending?
  end
end

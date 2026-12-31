# THE FOUR-WAY VERDICT ON A BROADCAST WHOSE ANSWER WE DID NOT GET.
#
# Shared by every model that puts a signed wire on the chain and then has to
# decide, later and from the outside, whether it landed: CdpRampTransaction
# (the cash-out), PendingTransaction (the treasury cosign seam and the
# self-custody rename), and Contests::PendingReconciler (a contest create).
#
# ── WHY THIS IS A CONCERN AND NOT TWO COPIES ───────────────────────────────
#
# Every caller uses this verdict to decide whether to REWIND a row, and a
# rewind is what lets a second full-amount transfer be built. Getting
# :ambiguous wrong in any copy double-sends real money. CdpRampTransaction
# carried the original and said so in its own comment — "there is one
# implementation, and both callers read it" — so when the treasury seam needed
# the same answer the method moved here rather than being copied.
#
# ── THE TWO TRAPS IT EXISTS TO CLOSE ───────────────────────────────────────
#
# 1. "No row" is NOT "never landed". An absent getSignatureStatuses row also
#    means in-flight and not-yet-indexed, and it means that for the whole life
#    of the blockhash. The life of a blockhash is counted in BLOCKS, not in
#    minutes: a transaction can land while the cluster's block height is at or
#    below its `lastValidBlockHeight`. So "can no longer land" is judged by the
#    chain: the FINALIZED block height is past the height recorded for the row.
#    The five-minute wall clock (BLOCKHASH_LAPSE) is kept as an added floor and
#    is never the proof. A block height that cannot be read proves nothing.
#
# 2. "An error" is NOT "failed". A status seen at `processed` describes a block
#    that can still be dropped with its fork. An error there may never become
#    final, and the same transaction can land in another block and succeed. A
#    status counts, for :landed and for :failed alike, only at `confirmed` or
#    `finalized` (send-verdict-needs-confirmed).
#
# ── THE REQUIREMENTS ON THE INCLUDING MODEL ────────────────────────────────
#
#   * a `broadcast_at` value, stamped immediately BEFORE the wire goes out
#   * a status row fetched with `searchTransactionHistory: true`
#   * `#send_last_valid_block_height` and `#record_send_ceiling!`, to hold the
#     ceiling on the height the wire can land in (below)
#
# Anchoring on anything written AFTER the broadcast (confirmed_at, updated_at)
# can declare a just-broadcast transaction dead while it is still perfectly
# landable — that is how CdpRampTransaction double-sent a user's USDC. And a
# plain `getTransaction` at `confirmed` returns nothing for a transaction that
# is merely unindexed, which reads as :never_landed here and is exactly the
# double-send this guards.
module OnchainSendVerdict
  extend ActiveSupport::Concern

  # THE FLOOR, NOT THE PROOF. No broadcast is called dead sooner than this
  # after its attempt, whatever the block height says.
  BLOCKHASH_LAPSE = 5.minutes

  # A recent blockhash is good for 150 blocks.
  BLOCKHASH_LIFETIME_BLOCKS = 150
  # Added to a ceiling. The height is read from one node and the blockhash may
  # have come from another that was a few blocks ahead; this covers the gap
  # many times over and costs about a minute, inside the floor.
  BLOCKHASH_CEILING_MARGIN = 150
  # A status below these describes a block that can still be dropped.
  FINAL_COMMITMENTS = %w[confirmed finalized].freeze
  # The commitment "past the last valid height" is read at. Once the FINALIZED
  # height is past it, every block the wire could be in is final, so a status
  # read made after that would have seen it.
  DEATH_COMMITMENT = "finalized".freeze
  # Seconds a block-height read may wait. A height is never worth a stalled
  # request: an unread one only means "not known dead yet".
  HEIGHT_WAIT_BUDGET = 5

  # Raised by a caller's re-read block when the status could not be read.
  # #chain_send_verdict answers :ambiguous.
  class Unread < StandardError; end

  # A CEILING on the block height a wire that ALREADY EXISTS can land in: the
  # height now, plus a blockhash's life, plus the margin. The wire's blockhash
  # is at least as old as this read, so its true last valid height is at or
  # below the answer. Nil when the height cannot be read: the caller records
  # nothing, and a row with no ceiling is never called dead.
  def self.blockhash_ceiling(client)
    height = Solana::Client.with_wait_budget(HEIGHT_WAIT_BUDGET) { client.get_block_height(commitment: "confirmed") }
    Integer(height) + BLOCKHASH_LIFETIME_BLOCKS + BLOCKHASH_CEILING_MARGIN
  rescue StandardError => e
    Rails.logger.warn("[send_verdict] block height unread, no ceiling recorded: #{e.class}")
    nil
  end

  # The cluster's finalized block height, or nil when it cannot be read.
  def self.finalized_block_height(client)
    Integer(Solana::Client.with_wait_budget(HEIGHT_WAIT_BUDGET) { client.get_block_height(commitment: DEATH_COMMITMENT) })
  rescue StandardError => e
    Rails.logger.warn("[send_verdict] finalized block height unread: #{e.class}")
    nil
  end

  def self.final?(status)
    status.is_a?(Hash) && FINAL_COMMITMENTS.include?(status["confirmationStatus"])
  end

  # Given this row's getSignatureStatuses value (`confirm_transaction(sig).dig("value", 0)`):
  #
  #   :landed        — confirmed/finalized with no err. The money MOVED.
  #   :failed        — confirmed/finalized WITH an err. Definitive: the funds
  #                    did NOT move, and this transaction never will move them.
  #   :never_landed  — absent from a HISTORY-SEARCHED lookup, past the floor,
  #                    and the chain says the wire can no longer land:
  #                    `block_height` (the FINALIZED height, read BEFORE the
  #                    status) is past the row's recorded ceiling, or
  #                    `nonce_advanced` (a nonce wire's nonce moved on, read
  #                    BEFORE the status). Verified-dead, not merely unseen.
  #   :ambiguous     — anything else, and the ONLY safe answer to most of them:
  #                    any status at `processed` (with or without an err), no
  #                    status inside the window, no recorded ceiling, or a
  #                    block height that could not be read.
  #
  # PURE: it reads nothing. A caller with no `block_height` and no
  # `nonce_advanced` can never be told :never_landed. #chain_send_verdict is
  # the form that reads the chain, in the order the proof needs.
  def send_verdict(status, block_height: nil, nonce_advanced: false, now: Time.current)
    if status
      return :ambiguous unless OnchainSendVerdict.final?(status)

      return status["err"].nil? ? :landed : :failed
    end

    send_expired?(block_height: block_height, nonce_advanced: nonce_advanced, now: now) ? :never_landed : :ambiguous
  end

  # Can a wire with NO status still land? False (it can, or nobody knows)
  # unless the floor has passed AND the chain has said so.
  def send_expired?(block_height: nil, nonce_advanced: false, now: Time.current)
    return false unless blockhash_lapsed?(now: now)
    return true if nonce_advanced

    ceiling = send_last_valid_block_height
    return false if ceiling.nil? || block_height.nil?

    block_height.to_i > ceiling.to_i
  end

  # No anchor is AMBIGUOUS, never verified-dead. A row broadcast before
  # `broadcast_at` existed, or one whose claim did not stamp it, must never be
  # rewound on the strength of a missing status.
  #
  # THE FLOOR ONLY. True here does not mean the wire is dead.
  def blockhash_lapsed?(now: Time.current)
    broadcast_at.present? && now > broadcast_at + BLOCKHASH_LAPSE
  end

  # THE VERDICT, WITH THE CHAIN READ IN THE ORDER THE PROOF NEEDS.
  #
  # `status` is the caller's own history-searched read. When it is present the
  # answer needs nothing more. When it is absent and the floor has passed, the
  # proof that the wire is dead is read (#send_expiry_proof), and THEN the
  # status is read a second time through the caller's block. The order is the
  # proof: the height is finalized first, so a transaction that landed at or
  # below it is visible to the read that follows. A status read before the
  # height could miss a landing made in between.
  #
  # The block returns the status value (nil for none), or raises: Unread, or
  # any read fault. A raise from the block or from the proof is answered
  # :ambiguous.
  def chain_send_verdict(status, client:, now: Time.current, &)
    judge_send(status, client: client, now: now, &).verdict
  end

  # A verdict TOGETHER WITH THE STATUS IT WAS JUDGED ON. The two must travel
  # as one value: when the caller's own read was absent, the verdict comes
  # from the SECOND read, and that read can show a landing or a failure. A
  # caller that then reads `err` off its first (nil) status raises, or worse,
  # reports the wrong transaction's error. Every caller that logs, shows or
  # stores what the chain said reads it from here.
  Judgment = Struct.new(:verdict, :status) do
    # The chain's error for a :failed verdict; nil for every other.
    def err = status.is_a?(Hash) ? status["err"] : nil
  end

  # #chain_send_verdict's full answer (see there for the read order).
  def judge_send(status, client:, now: Time.current)
    return Judgment.new(send_verdict(status, now: now), status) unless status.nil?

    ensure_send_ceiling!(client)
    return Judgment.new(:ambiguous, nil) unless blockhash_lapsed?(now: now)

    proof = send_expiry_proof(client)
    return Judgment.new(:ambiguous, nil) if proof.blank?

    reread = yield
    Judgment.new(send_verdict(reread, **proof, now: now), reread)
  rescue StandardError => e
    # Every fault lands here on purpose, a defect in a proof included: the
    # only answer a failed proof may give is the one that rewinds nothing.
    Rails.logger.warn("[send_verdict] proof or re-read failed, answering ambiguous: #{e.class}")
    Judgment.new(:ambiguous, status)
  end

  # What the chain says about whether this row's wire can still land, as the
  # keywords #send_verdict takes. Empty when it can, or when nothing is known.
  # A recent-blockhash wire: the finalized height, once it is past the row's
  # ceiling. A model whose wire is anchored on a durable nonce overrides this.
  def send_expiry_proof(client)
    ceiling = send_last_valid_block_height
    return {} if ceiling.nil?

    height = OnchainSendVerdict.finalized_block_height(client)
    height && height > ceiling.to_i ? { block_height: height } : {}
  end

  # A row that reached a verdict read with no ceiling is given one now. Any
  # read made after the wire was built is a valid ceiling, so this is as sound
  # as one recorded at the build; it only starts the count later.
  def ensure_send_ceiling!(client)
    return unless send_ceiling_recordable? && send_last_valid_block_height.nil?

    ceiling = OnchainSendVerdict.blockhash_ceiling(client)
    record_send_ceiling!(ceiling) if ceiling
  rescue StandardError => e
    Rails.logger.warn("[send_verdict] ceiling not recorded: #{e.class}")
  end

  # The recorded ceiling, or nil. The including model answers from its row.
  def send_last_valid_block_height
    respond_to?(:last_valid_block_height) ? last_valid_block_height : nil
  end

  # False for a wire a block height does not bound (a durable nonce).
  def send_ceiling_recordable?
    true
  end

  # Persist a ceiling for the wire this row names now. The including model
  # writes it guarded on that wire's signature, so a ceiling can never attach
  # to a later wire.
  def record_send_ceiling!(_height)
    false
  end
end

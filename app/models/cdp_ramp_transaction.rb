# One row per Coinbase CDP hosted-widget session (onramp = buy USDC into the
# user's wallet, offramp = sell USDC to fiat). Created BEFORE the session token
# is minted so partner_user_ref ("tm-<user_id>-<id>") exists to correlate the
# widget session with the Transaction Status API + (phase 2) webhooks.
#
# Two status fields, deliberately separate:
#   - status      — OUR local lifecycle (see STATUSES below)
#   - cdp_status  — the raw CDP status string, stored verbatim (the API enum
#                   conflicts between doc pages — handle unknown values
#                   defensively, never case-exhaustively)
#
# coinbase_transaction_id is the idempotency key for poll-job/webhook upserts.
# See docs/CDP_RAMP_INTEGRATION.md §9.
class CdpRampTransaction < ApplicationRecord
  include OnchainSendVerdict
  # partnerUserRef must be < 50 chars in the hosted URLs + status APIs.
  PARTNER_USER_REF_MAX = 49

  # Statuses BEFORE a CDP transaction exists for this session — nothing has
  # materialized Coinbase-side, so an expired session in one of these is safe
  # to expire locally (no funds can be in flight).
  PRE_CDP_STATUSES = %w[initiated token_minted returned].freeze
  TERMINAL_STATUSES = %w[success failed expired abandoned].freeze

  belongs_to :user

  # Local lifecycle:
  #   initiated    — row created, nothing minted yet
  #   token_minted — session token minted, hosted URL handed to the client
  #   returned     — user hit our redirectUrl (UX signal only — NEVER confirmation)
  #   cdp_created  — offramp: CDP transaction exists (TRANSACTION_STATUS_CREATED);
  #                  gates our USDC send within the 30-minute window
  #   sending      — offramp: our USDC transfer to to_address is in flight
  #   sent         — offramp: sent_signature recorded, awaiting CDP settlement
  #   success      — terminal: CDP reports the ramp completed
  #   failed       — terminal: CDP reports failure (incl. late offramp sends)
  #   expired      — terminal: session/cashout window lapsed before completion
  #   abandoned    — terminal: user never came back (stale sweep)
  enum :status, {
    initiated:    "initiated",
    token_minted: "token_minted",
    returned:     "returned",
    cdp_created:  "cdp_created",
    sending:      "sending",
    sent:         "sent",
    success:      "success",
    failed:       "failed",
    expired:      "expired",
    abandoned:    "abandoned"
  }, default: "initiated"

  enum :direction, { onramp: "onramp", offramp: "offramp" }

  # web2 = managed wallet (server can sign the offramp send),
  # web3 = Phantom (client signs).
  enum :wallet_mode, { web2: "web2", web3: "web3" }, prefix: :wallet

  validates :direction, presence: true
  validates :status, presence: true
  validates :wallet_address, presence: true
  validates :wallet_mode, presence: true
  validates :asset, presence: true
  validates :network, presence: true
  validates :partner_user_ref,
            uniqueness: true,
            length: { maximum: PARTNER_USER_REF_MAX },
            allow_nil: true
  validates :coinbase_transaction_id, uniqueness: true, allow_nil: true

  # Needs the row id, so it can't be a before_validation (same pattern as
  # Entry's id-bearing slug).
  after_create :assign_partner_user_ref

  scope :recent, -> { order(created_at: :desc) }
  scope :active, -> { where.not(status: TERMINAL_STATUSES) }

  def terminal?
    TERMINAL_STATUSES.include?(status)
  end

  def pre_cdp?
    PRE_CDP_STATUSES.include?(status)
  end

  def sell_amount
    return nil if sell_amount_value.nil?
    BigDecimal(sell_amount_value.to_s)
  end

  # ErrorLog target compatibility — rescue_and_log / the poll jobs set
  # target_name = target.slug. No slug COLUMN (the correlation key doubles as
  # the identifier); this method preserves the shared ErrorLog target contract.
  def slug
    partner_user_ref || "cdp-ramp-#{id}"
  end

  # ── State transitions — server-side only, never raw status writes ─────────
  # Each guard makes the transition idempotent and refuses to downgrade a
  # further-along row (a stale poll/return hit can't rewind the lifecycle).
  # All return false on a refused transition instead of raising.
  #
  # THE GUARD THAT COUNTS IS IN THE WRITE. Every transition is one UPDATE
  # conditional on the state it expects (#transition!), so an object loaded
  # before a rival moved the row cannot write the row backwards. The check on
  # this object's own attributes is only the cheap early answer.

  NON_TERMINAL_STATUSES = (statuses.keys - TERMINAL_STATUSES).freeze

  # Session token minted + hosted URL handed to the client.
  def mark_token_minted!
    return false unless initiated?

    transition!({ status: "initiated" }, status: "token_minted")
  end

  # Redirect-page hit. UX signal ONLY — never confirmation (the redirect
  # carries no documented params). Stamps returned_at once; advances status
  # only when nothing further has already happened.
  #
  # Two conditional writes, each on its own fact. A stale object that still
  # reads token_minted must not write `returned` over a row the poll has
  # moved to cdp_created or a send has moved to sending: that would re-open
  # the send for a cash-out whose transfer is already out.
  def mark_returned!
    return false if terminal?

    transition!({ status: NON_TERMINAL_STATUSES, returned_at: nil }, returned_at: Time.current) if returned_at.blank?
    transition!({ status: %w[initiated token_minted] }, status: "returned") if initiated? || token_minted?
    true
  end

  # Offramp: the CDP transaction exists (TRANSACTION_STATUS_CREATED) — gates
  # our USDC send within the 30-minute cashout window.
  #
  # Conditional on the row still being pre-CDP. Two poll jobs can hold one
  # row; without the condition the slower one wrote cdp_created over a row
  # the faster one's send had already moved to sending, and the next send
  # job built a second transfer.
  def mark_cdp_created!
    return false unless pre_cdp?

    transition!({ status: PRE_CDP_STATUSES }, status: "cdp_created")
  end

  # Offramp send (managed mode): the signature is persisted in the SAME write
  # that flips the status — i.e. durably recorded BEFORE any broadcast attempt
  # completes. That is the verify-before-retry anchor: a crash/timeout between
  # broadcast and confirmation leaves the signature on the row so the next run
  # checks it on-chain instead of blind-resending (Cdp::OfframpSendJob).
  #
  # broadcast_at records the actual broadcast-attempt time — the send job's
  # blockhash-lapse verdict anchors HERE, never on confirmed_at (the user's
  # confirmation click can legally precede the broadcast by minutes).
  #
  # last_valid_block_height is the CEILING on the block height this wire can
  # land in (OnchainSendVerdict.blockhash_ceiling, read by the caller after the
  # wire was built). It is written in the same statement as the signature it
  # belongs to, nil included, so a ceiling never outlives its wire. A nil is
  # filled in by the first verdict read (#record_send_ceiling!).
  #
  # THE CLAIM IS ONE CONDITIONAL UPDATE (#transition!): it wins only
  # while the ROW, not this object, is still cdp_created.
  # Two jobs that both loaded the row as cdp_created both build a wire; one
  # claim wins and the other answers false, so its wire is never broadcast.
  def mark_sending!(signature, last_valid_block_height: nil)
    return false if signature.blank?
    return true if sending? && sent_signature == signature
    return false unless cdp_created?

    transition!({ status: "cdp_created" },
                status: "sending", sent_signature: signature, broadcast_at: Time.current,
                last_valid_block_height: last_valid_block_height)
  end

  # EVERY WRITE THAT MOVES THE ROW IS CONDITIONAL ON THE ROW IT WAS JUDGED ON.
  #
  # The callers of the transitions here read the network between loading the
  # row and acting: the send paths read the chain up to three times (the
  # status, the finalized block height, the status again). A guard on this
  # object's own attributes then says only what the row was when it was
  # loaded. `update!` on top of it writes whatever a rival run did in between
  # out of existence: a run that proved signature A dead wiped signature B,
  # which a rival had just sent, and queued a third transfer while B could
  # still land.
  #
  # So the write names the state it expects in its WHERE clause and reports
  # whether it won. Either way this object is reloaded, so the caller sees
  # the row as it now is. It is a plain UPDATE: no validation and no callback
  # runs. No validation reads a column written here, and the model has no
  # update callback.
  def transition!(expected, **attrs)
    won = self.class.where(id: id).where(expected).update_all(attrs.merge(updated_at: Time.current)) == 1
    reload
    won
  end
  private :transition!

  # OnchainSendVerdict: give the outstanding send a ceiling it did not get at
  # its claim. Guarded on the signature, so it can only attach to that wire.
  def record_send_ceiling!(height)
    return false if height.nil? || !sending? || sent_signature.blank?

    won = self.class.where(id: id, status: "sending", sent_signature: sent_signature, last_valid_block_height: nil)
                    .update_all(last_valid_block_height: height) == 1
    if won
      self.last_valid_block_height = height
      clear_attribute_changes([:last_valid_block_height])
    end
    won
  end

  # Offramp send confirmed on-chain (managed mode, from :sending) or a
  # client-reported + server-verified Phantom send (from :cdp_created — the
  # client broadcast, so there is no local :sending step). Refuses to
  # overwrite a DIFFERENT already-recorded signature.
  #
  # Conditional on the status and the signature this object holds
  # (#transition!): a landing proved for one signature is never
  # recorded on a row that has since moved to another.
  def mark_sent!(signature = nil)
    return true if sent? && (signature.blank? || sent_signature == signature)
    return false unless cdp_created? || sending?
    return false if signature.present? && sent_signature.present? && sent_signature != signature

    attrs = { status: "sent" }
    attrs[:sent_signature] = signature if signature.present?
    transition!({ status: status, sent_signature: sent_signature }, **attrs)
  end

  # THE FOUR-WAY VERDICT on a recorded send (:landed / :failed / :never_landed
  # / :ambiguous), plus BLOCKHASH_LAPSE and #blockhash_lapsed?, now live in
  # OnchainSendVerdict. They moved there — rather than being copied — when the
  # treasury cosign seam needed the same answer, because a rewind on a wrong
  # :ambiguous double-sends real money and this file's own comment said there
  # must be one implementation. `CdpRampTransaction::BLOCKHASH_LAPSE` still
  # resolves; it is found through the included module.

  # DELIBERATE rewind — the one exception to "never rewind", allowed only
  # after an on-chain verification proved the broadcast definitively failed
  # (getSignatureStatuses returned an err at confirmed or finalized, or the
  # finalized block height passed the send's last valid height with the
  # signature never appearing). Clears the dead signature, its broadcast_at
  # anchor AND its block-height ceiling so a fresh, fully re-guarded attempt
  # can build a new transaction with its own.
  #
  # `signature` is THE ONE THE CALLER PROVED DEAD, read before its chain
  # reads. The rewind is one conditional UPDATE on status sending AND that
  # signature (#transition!, as PendingTransaction#rewind_broadcast!
  # is), and answers whether it won. A caller queues or builds the next
  # attempt ONLY on true: false means the row moved on while the chain was
  # being read, and the send it now names was never judged.
  def reset_failed_send!(signature = sent_signature)
    return false if signature.blank?

    transition!({ status: "sending", sent_signature: signature },
                status: "cdp_created", sent_signature: nil, broadcast_at: nil, last_valid_block_height: nil)
  end

  # ── THE FAILED-SEND CAP (cap-cashout-failed-send-rearms) ─────────────────
  #
  # How many of a Phantom cash-out's sends may land and FAIL on chain before
  # the row stops re-arming. The third failure ends the row, so it allows two
  # re-arms.
  #
  # WHY IT EXISTS. The house is the fee payer on the Phantom cash-out wire, and
  # a wire that executes and fails still charges its fee payer. A player can
  # build a wire that passes the server's pre-flight simulation and fails on
  # landing (a Lighthouse AssertSysvarClock on a slot a few blocks ahead, or
  # the USDC moved out between cosign and broadcast). Every :failed verdict
  # used to re-arm the row for another house-signed wire, uncounted, so only
  # the send window and the cdp_offramp_send/user throttle bounded the loop.
  # No allow-list can close that, because any pass-then-fail condition works.
  # The bound belongs on the row.
  #
  # WHY THREE. No other cash-out retry constant exists to match, so this is the
  # conservative pick: a player whose first send fails for an honest reason
  # (Phantom's own Lighthouse guard tripping, a balance race) still gets two
  # more, and a hostile row costs the house at most three failed landings.
  # Mr. McRitchie may move it; docs/CDP_RAMP_INTEGRATION.md §10 names it.
  #
  # Only :failed counts. A :never_landed send never executed, so it charged the
  # house nothing; it is the legitimate "the browser never broadcast" retry,
  # and BLOCKHASH_LAPSE already spaces those out.
  MAX_FAILED_SENDS = 3

  # Count one send that landed and FAILED on chain, then re-arm the row or end
  # it. Called by Cdp::OfframpSendsController#cosign under the row lock, and
  # only on a :failed #send_verdict — the one case where the funds provably did
  # not move but the house provably paid.
  #
  #   :rearmed   — below the cap: the same rewind as #reset_failed_send!, plus
  #                the count.
  #   :exhausted — the cap is reached: the row ends :failed and can never be
  #                claimed again. The last dead signature stays on it.
  #   false      — the row is not :sending, so there is nothing to count.
  #
  # `>=`, not `==`: a row counted past the cap (the constant lowered while the
  # row was live) must still end, not re-arm forever.
  #
  # `signature` is the one the caller proved failed. Both writes are
  # conditional on status sending, that signature AND the count this object
  # holds (#transition!), so one failed landing is counted once and
  # never against a send that was not judged. A lost write answers false.
  def rearm_after_failed_send!(signature = sent_signature)
    return false unless sending?
    return false if signature.blank?

    expected = { status: "sending", sent_signature: signature, failed_send_count: failed_send_count }
    count = failed_send_count + 1
    if count >= MAX_FAILED_SENDS
      transition!(expected, status: "failed", failed_send_count: count) && :exhausted
    else
      transition!(expected, status: "cdp_created", sent_signature: nil, broadcast_at: nil,
                            last_valid_block_height: nil, failed_send_count: count) && :rearmed
    end
  end

  # A row the cap closed, as opposed to one Coinbase reported failed. The
  # send endpoints read it to tell the player to start a new cash-out.
  def failed_sends_exhausted?
    failed? && failed_send_count >= MAX_FAILED_SENDS
  end

  # The three terminal writes win only while the ROW is not terminal, so a
  # stale object cannot write one terminal state over another.
  def mark_success!
    return false if terminal?

    transition!({ status: NON_TERMINAL_STATUSES }, status: "success")
  end

  def mark_failed!
    return false if terminal?

    transition!({ status: NON_TERMINAL_STATUSES }, status: "failed")
  end

  def mark_expired!
    return false if terminal?

    transition!({ status: NON_TERMINAL_STATUSES }, status: "expired")
  end

  private

  def assign_partner_user_ref
    return if partner_user_ref.present?
    update_column(:partner_user_ref, "tm-#{user_id}-#{id}")
  end
end

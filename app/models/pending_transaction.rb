class PendingTransaction < ApplicationRecord
  include Sluggable

  belongs_to :target, polymorphic: true, optional: true

  validates :tx_type, presence: true
  validates :serialized_tx, presence: true
  validates :status, inclusion: { in: %w[pending submitted confirmed expired failed] }

  # Single-use broadcast signatures (Lazarus audit #8 residual). A finalized
  # tx_signature may back at most ONE PendingTransaction — mirrors the
  # entries.onchain_tx_signature guard. allow_nil keeps unbroadcast rows
  # (signature is set only once submitted) unconstrained; the partial unique DB
  # index (20260601000001) is the race-safe backstop, this gives a clean error.
  validates :tx_signature, uniqueness: true, allow_nil: true

  # BL4 (Stage 3 audit) bug fix: name_slug includes `id`, which is nil during
  # Sluggable's before_save. Without intervention, every row got slug "ptx-"
  # → unique index meant only ONE PendingTransaction could exist at a time
  # (treasury blocker). Use tmp-unique slug during INSERT, then overwrite
  # with canonical "ptx-<id>" after_create.
  after_create :update_slug_with_id

  scope :pending, -> { where(status: "pending") }
  scope :confirmed, -> { where(status: "confirmed") }

  # CLAIMED, VERDICT NOT YET IN — the same state `#awaiting_broadcast_verdict?`
  # and `#awaiting_reconciliation?` describe for a row already in hand.
  #
  # It exists because those two predicates cannot be asked of a row nobody has
  # FOUND yet, and a console that must find one had no scope to reach for but
  # `.pending` — which excludes exactly these rows.
  # /admin/authorities did that, and a stranded eviction disappeared from the
  # one page that exists to resolve it (/tasks/stranded-eviction-has-no-door).
  scope :submitted, -> { where(status: "submitted") }

  # What the operator is actually being asked to sign — `pending` minus the rows
  # marked stale. This is the ONLY count the Signatures badge should ever show:
  # `pending` alone was 11 on production the day the badge was built, and 10 of
  # those were dead `enter_contest` rows from June and July. A badge that cries
  # wolf on its first day never gets looked at again.
  scope :awaiting_signature, -> { operator_queue.pending.where(stale: false) }

  # Rows a PLAYER's own wallet signs and the server only relays: a
  # self-custody username rename (Usernames::Rename). No operator cosigns one,
  # so they are kept out of the treasury queue and its badge.
  PLAYER_RELAY_TX_TYPES = %w[set_username].freeze
  scope :operator_queue, -> { where.not(tx_type: PLAYER_RELAY_TX_TYPES) }

  def name_slug
    id ? "ptx-#{id}" : "ptx-tmp-#{SecureRandom.hex(8)}"
  end

  def parsed_metadata
    metadata.present? ? JSON.parse(metadata) : {}
  end

  # The nonce a durable-nonce settle was built on ({account, authority, value}),
  # or nil for a blockhash row. A nonce row is cosigned with bin/settle-nonce,
  # never Phantom.
  def durable_nonce
    parsed_metadata["durable_nonce"].presence
  end

  def nonce_anchored?
    durable_nonce.present?
  end

  def pending?
    status == "pending"
  end

  def confirmed?
    status == "confirmed"
  end

  # CLAIMED — the wire went out (or may have) and no verdict has settled it.
  # The union of `#awaiting_broadcast_verdict?` and `#awaiting_reconciliation?`,
  # which split the same status on whether the row names its transaction. A
  # surface that must decide WHETHER to show the row asks this; one that must
  # decide WHAT TO OFFER asks the two below it.
  def submitted?
    status == "submitted"
  end

  # ════════════════════════════════════════════════════════════════════════
  # THE BROADCAST SEAM
  # ════════════════════════════════════════════════════════════════════════
  #
  # One rule, on the model, because TWO controllers broadcast these rows
  # (Admin::PendingTransactionsController and Admin::AuthoritiesController) and
  # the rule decides whether treasury money can move twice. Two copies of it is
  # how the two paths drift.
  #
  # ── WHY `pending?` IS NOT ENOUGH ───────────────────────────────────────────
  #
  # A broadcast is a state READ, a simulation, a send, and then a verification
  # that costs one RPC call per claimed signer. `raise unless @tx.pending?` is a
  # read, not a claim: two requests can both pass it, both reach
  # `simulate_and_broadcast`, and both put a wire on the chain. Each rebuild
  # mints fresh bytes, so the two wires carry different blockhashes and
  # different signatures — two settlements land, and only one is ever
  # reconciled. A double-click is enough; no attacker is required.
  #
  # ── AND WHY NOT `with_lock` ────────────────────────────────────────────────
  #
  # Not because it ties up a pooled connection — the connection is checked out
  # for the duration of the request either way, `with_lock` or not. The cost is
  # that `with_lock` opens a TRANSACTION and takes a ROW LOCK, and then holds
  # both across the RPC round trips inside the block: the simulation, the send,
  # and a confirmation poll that is allowed to run for 30 seconds before it
  # gives up. A second request for the same row would BLOCK for the whole of
  # the first one's work and only then discover it had lost — a long stall
  # ending in the same refusal. A single conditional UPDATE gets the identical
  # exclusion and fails the loser FAST: the database decides, exactly one
  # caller is told it won, and the lock lives only for that one statement.
  #
  # ── THE SIGNATURE IS KNOWN BEFORE THE SEND, SO IT IS STAMPED BEFORE THE SEND ─
  #
  # A Solana transaction's signature is the first 64 bytes of its own signed
  # wire. It is a FACT ABOUT THE BYTES, not an answer the RPC gives us — see
  # `Solana::Vault#signature_for_wire`. So the claim stamps it, in the same
  # statement that takes the claim, before anything is sent.
  #
  # That ordering is what keeps a failed broadcast RECOVERABLE. The earlier
  # design stamped the signature from the RPC's reply, so any failure that ate
  # the reply left a claimed row with NO signature and no way to ask the chain
  # what had happened to it — `#rebuild` refused it, `#broadcast` refused it,
  # `#confirm` needed a signature that did not exist, and the only way out was
  # a Rails console. With the signature stamped up front there is always a
  # handle: `#reconcile_broadcast!` asks the chain and the four-way verdict
  # decides. Cdp::OfframpSendJob persists its signature before the send for
  # exactly this reason.
  include OnchainSendVerdict

  # WIN THE RIGHT TO BROADCAST, AND RECORD WHAT IS ABOUT TO GO OUT — one
  # statement, so the row can never be claimed without naming its transaction.
  # True to exactly one caller; false to everyone who arrives after. Reloads
  # either way, so a refusal can name the state the row is ACTUALLY in.
  #
  # `broadcast_at` is stamped here and nowhere else: it is the anchor
  # `#blockhash_lapsed?` measures from, and it must mean "the moment before the
  # wire went out" for the :never_landed verdict to be a proof rather than a
  # guess.
  #
  # RAISES ActiveRecord::RecordNotUnique if `signature` already backs another
  # row (the partial unique index on tx_signature). That is the correct answer
  # and it happens HERE, before the send: the claim is not taken, so nothing is
  # stranded and nothing is broadcast twice.
  #
  # `last_valid_block_height` is the CEILING on the block height this wire can
  # land in (OnchainSendVerdict.blockhash_ceiling), when the caller has read
  # one. A row built with one keeps it (a rename records it at its build). A
  # claim that brings none leaves the column as it is; the first verdict read
  # fills an empty one in (#record_send_ceiling!). #rewind_broadcast! clears
  # it, so a rebuilt wire never inherits the ceiling of the wire before it.
  def claim_for_broadcast!(signature, last_valid_block_height: nil)
    raise ArgumentError, "a broadcast claim must name the signature it is about to send" if signature.blank?

    stamp = { status: "submitted", tx_signature: signature, broadcast_at: Time.current, updated_at: Time.current }
    stamp[:last_valid_block_height] = last_valid_block_height if last_valid_block_height
    won = self.class.where(id: id, status: "pending").update_all(stamp) == 1
    reload
    won
  end

  # GIVE THE CLAIM BACK — the one exception to "never rewind".
  #
  # LEGAL ON A PROOF AND NOTHING ELSE. There are exactly two proofs:
  #
  #   1. `Solana::Vault::PreflightRejected` — the simulation refused the wire
  #      or could not be run, so `client.send_transaction` was never called.
  #      Nothing left this server.
  #   2. `#send_verdict` returned :never_landed or :failed — the CHAIN says so.
  #      For a settle row the contest account must also read Open or Locked
  #      at `finalized` (`#settle_rewind_hold`).
  #
  # A failure of the SEND is not a proof and never rewinds. See
  # `#reconcile_broadcast!` for why the exception object cannot be read as one.
  #
  # Guarded on the exact signature the caller proved dead, so a rewind can
  # never clear a signature some other request has just stamped, and can never
  # act on a row that has moved on since the caller read it.
  def rewind_broadcast!(signature)
    return false if signature.blank?

    won = self.class.where(id: id, status: "submitted", tx_signature: signature)
                    .update_all(status: "pending", tx_signature: nil, broadcast_at: nil,
                                last_valid_block_height: nil, updated_at: Time.current) == 1
    reload
    won
  end

  # ── WHAT BOUNDS THIS ROW'S WIRE (OnchainSendVerdict) ────────────────────
  #
  # A recent-blockhash wire is bounded by a block height, held in
  # `last_valid_block_height`. A wire anchored on a durable nonce is not: it
  # can land for as long as its nonce holds the value it was built on, so no
  # height is read for it and none is recorded. It is dead when the nonce has
  # moved on (#send_expiry_proof).

  # The nonce this row's wire is anchored on ({ account:, value: }), or nil
  # for a recent-blockhash wire. Two builders write it: a nonce-anchored
  # settle (`durable_nonce`) and the authority console (`console_nonce`).
  def send_nonce
    meta = parsed_metadata
    if (settle = meta["durable_nonce"].presence)
      { account: settle["account"] || settle["pubkey"], value: settle["value"] }
    elsif (console = meta["console_nonce"].presence)
      { account: console["pubkey"], value: console["value"] }
    end
  end

  def send_last_valid_block_height
    send_nonce ? nil : last_valid_block_height
  end

  def send_ceiling_recordable?
    send_nonce.nil?
  end

  # Guarded on the status and the signature the row holds now, so a ceiling
  # can only attach to the wire it was read for.
  def record_send_ceiling!(height)
    return false if height.nil? || !send_ceiling_recordable?

    won = self.class.where(id: id, status: status, tx_signature: tx_signature, last_valid_block_height: nil)
                    .update_all(last_valid_block_height: height) == 1
    if won
      self.last_valid_block_height = height
      clear_attribute_changes([:last_valid_block_height])
    end
    won
  end

  # A nonce wire is dead once its nonce account, read at `finalized`, holds a
  # value other than the one the wire was built on: either this wire spent it
  # (and the status read that follows shows the landing) or another
  # transaction did (and this wire can never land). An account that cannot be
  # read, or is not initialized, proves nothing.
  #
  # NOR DOES AN ACCOUNT THE SYSTEM PROGRAM DOES NOT OWN. Only the System
  # Program writes a nonce account, so only an account it owns is one. Bytes
  # at that address under any other owner are somebody else's layout, and a
  # "different nonce" parsed out of them would be a death proof made of
  # arbitrary data. A reply that names no owner is refused the same way: a
  # rewind needs the proof, and the lack of one only waits.
  def send_expiry_proof(client)
    nonce = send_nonce
    return super unless nonce
    return {} if nonce[:account].blank? || nonce[:value].blank?

    value = client.get_account_info(nonce[:account], commitment: OnchainSendVerdict::DEATH_COMMITMENT)&.dig("value")
    return {} unless value.is_a?(Hash) && value["owner"] == Solana::ConsoleNonce::SYSTEM_PROGRAM_B58

    data = value.dig("data", 0)
    return {} if data.blank?

    account = Solana::NonceAccount.parse(Base64.decode64(data).b)
    account.initialized? && account.nonce != nonce[:value] ? { nonce_advanced: true } : {}
  end

  # BROADCAST, VERDICT NOT YET IN. The normal post-claim state: the row names
  # its transaction, so `#reconcile_broadcast!` can always ask the chain what
  # happened to it. Never a dead end.
  def awaiting_broadcast_verdict?
    status == "submitted" && tx_signature.present?
  end

  # LEGACY ONLY — a claimed row carrying no signature.
  #
  # `#claim_for_broadcast!` cannot produce this state any more; it stamps the
  # signature in the same statement that takes the claim. It survives for rows
  # claimed by the OLDER code, which stamped from the RPC's reply and therefore
  # left nothing behind when that reply was lost. Those rows have no handle to
  # ask the chain with, so they are still reconciled by hand through `#confirm`
  # (an operator finds the signature on chain and posts it, and it is VERIFIED
  # before it is written).
  def awaiting_reconciliation?
    status == "submitted" && tx_signature.blank?
  end

  # ASK THE CHAIN WHAT HAPPENED, THEN ACT ON THE ANSWER.
  #
  # Takes the row's getSignatureStatuses value — which the caller MUST fetch
  # with `searchTransactionHistory: true` (`Solana::Client#confirm_transaction`
  # does) — and applies `OnchainSendVerdict#send_verdict`:
  #
  #   :landed       — left alone HERE. The caller still owes the OPSEC-010/011
  #                   verification before any DB state flips; this method has
  #                   no cosigner context and must not confirm on its own.
  #   :failed       — landed WITH an on-chain error, at confirmed or finalized.
  #                   Definitive: the treasury did not move. Rewound, so the
  #                   operator can rebuild. This is the case
  #                   Solana::TxVerifier cannot record — it refuses anything
  #                   carrying meta.err — which is why the door is here and
  #                   not on `#confirm`.
  #   :never_landed — absent from a history-searched lookup, past the floor,
  #                   and the chain says the wire is dead: the finalized block
  #                   height is past the row's ceiling, or its nonce has moved
  #                   on. Rewound.
  #   :ambiguous    — still landable, an error not yet final, a block height
  #                   that could not be read, or the RPC is lagging. NOTHING
  #                   CHANGES. The row stays claimed and un-rebuildable, which
  #                   is the entire point: a rewind here is a double-send.
  #
  # THE PROOF IS READ HERE (OnchainSendVerdict#chain_send_verdict), through the
  # vault's client: the height or the nonce first, then the status a second
  # time. A caller that has ALREADY proved a nonce wire dead in that order (the
  # authority console advances its own nonce, then reads the status again)
  # passes `nonce_advanced: true` and nothing more is read.
  #
  # A settle_contest row rewinds on neither verdict until its contest account
  # allows it (#settle_rewind_hold), which answers in the verdict's place:
  #
  #   :contest_settled — the account reads Settled. NOTHING CHANGES here; the
  #                      caller settles the contest.
  #   :rewind_held     — the account is absent, reads anything else, or could
  #                      not be read. NOTHING CHANGES.
  #
  # Returns the verdict so the caller can tell the operator what it did. The
  # status that verdict was judged on is #broadcast_judgment afterwards: a
  # caller that goes on to act on what the chain said reads it from there,
  # never from the status it passed in, which the second read may have
  # superseded.
  attr_reader :broadcast_judgment

  def reconcile_broadcast!(status, now: Time.current, vault: nil, nonce_advanced: false)
    # The signature is read ONCE, before any chain read, and every act below
    # names it: the rewind is conditional on the row still holding it.
    signature = tx_signature
    judged =
      if nonce_advanced || status
        OnchainSendVerdict::Judgment.new(send_verdict(status, nonce_advanced: nonce_advanced, now: now), status)
      else
        vault ||= Solana::Vault.new
        judge_send(status, client: vault.client, now: now) do
          vault.client.confirm_transaction(signature).dig("value", 0)
        end
      end
    @broadcast_judgment = judged
    verdict = judged.verdict
    return verdict unless %i[failed never_landed].include?(verdict)

    held = settle_rewind_hold(vault)
    return held if held

    case verdict
    when :failed
      # The error is the judged status's own. The verdict can come from the
      # SECOND read, with the caller's `status` nil (OnchainSendVerdict::Judgment).
      Rails.logger.warn("[treasury][reconcile] #{slug} tx failed on chain " \
                        "err=#{judged.err.inspect} sig=#{signature} — rewound for a rebuild")
      note_settlement_failure!(self.class.settle_failed_message(signature, judged.err)) if rewind_broadcast!(signature)
    when :never_landed
      Rails.logger.warn("[treasury][reconcile] #{slug} sig=#{signature} never landed " \
                        "(blockhash window lapsed) — rewound for a rebuild")
      note_settlement_failure!(self.class.settle_expired_message(signature)) if rewind_broadcast!(signature)
    end

    verdict
  end

  # ── THE CONTEST ACCOUNT DECIDES A SETTLE REWIND ─────────────────────────
  #
  # A signature with no status is not proof that a settle never landed. The
  # contest account is read at `finalized`, and only Open or Locked says
  # nothing was paid.
  REWINDABLE_CONTEST_STATUSES = %w[Open Locked].freeze
  SETTLE_ACCOUNT_COMMITMENT = "finalized".freeze

  # What stops this row's rewind, or nil when nothing does: a row that is not
  # a settle, or a settle whose contest account reads Open or Locked.
  # :contest_settled when it reads Settled. :rewind_held when the account is
  # absent, reads any other status, or the read raises: a failed read permits
  # nothing.
  def settle_rewind_hold(vault = nil)
    contest = settlement_contest
    return nil unless contest

    onchain = (vault || Solana::Vault.new).read_contest(contest.slug, commitment: SETTLE_ACCOUNT_COMMITMENT)
    state = onchain && onchain[:status]
    return nil if REWINDABLE_CONTEST_STATUSES.include?(state)

    Rails.logger.warn("[treasury][reconcile] #{slug} not rewound: contest #{contest.slug} reads " \
                      "#{state.inspect} at #{SETTLE_ACCOUNT_COMMITMENT}")
    state == "Settled" ? :contest_settled : :rewind_held
  rescue StandardError => e
    Rails.logger.warn("[treasury][reconcile] #{slug} not rewound: contest account unreadable " \
                      "#{e.class}: #{e.message.to_s[0, 140]}")
    :rewind_held
  end

  # ── A SETTLE THAT DID NOT PAY SAYS SO ON ITS CONTEST ────────────────────
  #
  # A rewound settle_contest row is `pending` again and can be rebuilt, which
  # is the retry. The reason it needs one is written on the contest
  # (Contest::Settlement#record_settlement_failure!), so the contest page and
  # this queue both show why a graded contest is still unpaid. Every sentence
  # ends with what the operator does next.
  SETTLE_RETRY = "Nothing was paid. Rebuild the settle transaction and cosign it again.".freeze

  def self.settle_failed_message(signature, err)
    "The settle transaction landed and failed on chain (#{err.inspect.truncate(120)}), signature #{signature}. #{SETTLE_RETRY}"
  end

  def self.settle_expired_message(signature)
    "The settle transaction expired: it never landed and its blockhash can no longer land, " \
      "signature #{signature}. #{SETTLE_RETRY}"
  end

  def self.settle_refused_message(error)
    "The settle transaction was refused before it was sent (#{error.to_s.truncate(200)}). #{SETTLE_RETRY}"
  end

  def self.settle_refused_settled_message(error)
    "The settle transaction was refused before it was sent (#{error.to_s.truncate(200)}). The contest account " \
      "reads Settled on chain: its winners are paid. Do not rebuild it; confirm the contest with the " \
      "transaction that settled it."
  end

  def self.settle_refused_unread_message(error)
    "The settle transaction was refused before it was sent (#{error.to_s.truncate(200)}). The contest account " \
      "could not be read as Open or Locked, so whether it paid is not known. Read the contest account before rebuilding."
  end

  # The contest this row settles, or nil for every other kind of row.
  def settlement_contest
    target if tx_type == Contest::Settlement::SETTLE_TX_TYPE && target.is_a?(Contest)
  end

  def note_settlement_failure!(reason)
    settlement_contest&.record_settlement_failure!(reason)
  end

  # The reason for a settle the simulation refused. "Nothing was paid" is
  # written only when the contest account says so (#settle_rewind_hold).
  def note_settle_refused!(error, vault: nil)
    return unless settlement_contest

    note_settlement_failure!(
      case settle_rewind_hold(vault)
      when nil then self.class.settle_refused_message(error)
      when :contest_settled then self.class.settle_refused_settled_message(error)
      else self.class.settle_refused_unread_message(error)
      end
    )
  end

  # Every vault signer recorded against this transaction, oldest schema first.
  #
  # FALLS BACK TO THE SINGULAR COLUMN rather than returning empty. Rows
  # confirmed before `cosigner_addresses` existed carry their one signer in
  # `cosigner_address`, and a reader that returned `[]` for them would report a
  # settled payout as authorised by nobody — a worse answer than the partial
  # one the old schema could give. The fallback is not a backfill: it is how
  # the two eras are read through one method.
  def all_cosigners
    recorded = Array(cosigner_addresses).reject(&:blank?)
    return recorded if recorded.any?

    [cosigner_address].compact.reject(&:blank?)
  end

  # How many vault signatures this transaction's action needs ON CHAIN, or nil
  # when the type is not one this app cosigns. Nil rather than a guess: a number
  # here that is too low is exactly the defect that took six treasury paths down.
  #
  # THIS IS NOT THE NUMBER A UI SHOULD SIZE A FORM FROM. It is what the PROGRAM
  # demands. What a form needs is how many slots
  # THIS BUILD will actually reserve, which is `extra_cosigners_needed` below.
  # Sizing a control from `required_signatures - 2` is how the page came to ask
  # for a wallet the server then refused.
  def required_signatures
    Solana::CosignPlan.new(tx_type: tx_type).required_signatures
  rescue Solana::CosignPlan::InvalidCosignerError, Solana::Governance::UnknownActionError
    nil
  end

  # How many EXTRA cosigner wallets the operator must supply for this row —
  # THE SAME METHOD THE SERVER SIZES ITS VALIDATION FROM.
  #
  # ONE SOURCE OF TRUTH, ON PURPOSE. When the view derived this number
  # separately it disagreed with the server: the page rendered a
  # second-wallet control (three signatures minus two named) while
  # `CosignPlan#validate_extras!` sized `needed` at zero, so the operator picked
  # a wallet and `#rebuild` refused it 422. Two
  # derivations of one number is the defect class this whole change exists to
  # remove, so the view asks this and the server asks the plan, and they are the
  # same call.
  def extra_cosigners_needed
    Solana::CosignPlan.new(tx_type: tx_type).extra_cosigners_needed
  rescue Solana::CosignPlan::InvalidCosignerError, Solana::Governance::UnknownActionError
    0
  end

  # ── THE PLATFORM'S SECOND SIGNATURE (Solana::PlatformCosigner) ──────────
  #
  # The platform cosigner address this row's last build was signed with, or
  # nil when the platform did not sign it. Written by Contest#settle_onchain!
  # and by every rebuild, so a broadcast can tell a platform-signed row from
  # one whose named slot is a Phantom wallet.
  def platform_cosigner
    parsed_metadata["platform_cosigner"].presence
  end

  # Whether a Co-sign of this row takes the platform's signature on its own
  # (a settle on a three-signature chain with the cosigner configured). Same
  # call the rebuild makes, so the page and the server cannot disagree.
  def platform_cosigned?
    return false if nonce_anchored?

    Solana::CosignPlan.new(tx_type: tx_type).platform_cosign?
  rescue Solana::CosignPlan::InvalidCosignerError, Solana::Governance::UnknownActionError
    false
  end

  # Whether the operator may ASK for the platform's signature on this row (the
  # other three-signature types).
  def platform_cosign_offered?
    return false if nonce_anchored? || platform_cosigned?

    Solana::CosignPlan.new(tx_type: tx_type).platform_cosign?(requested: true)
  rescue Solana::CosignPlan::InvalidCosignerError, Solana::Governance::UnknownActionError
    false
  end

  # Whether the server and the platform cosigner may complete this row alone.
  def platform_completable?
    return false if nonce_anchored?

    Solana::CosignPlan.new(tx_type: tx_type).platform_completes?
  rescue Solana::CosignPlan::InvalidCosignerError, Solana::Governance::UnknownActionError
    false
  end

  # Whether a signed entry wire is provably dead is not judged here: it is one
  # rule, Entry::Payment#payment_release_allowed?, applied by
  # Entries::PaymentSettlement (ContestsController#recover_pending_entry calls it).

  private

  def update_slug_with_id
    update_column(:slug, "ptx-#{id}")
  end
end

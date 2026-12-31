# frozen_string_literal: true

require "test_helper"

# THE SWEEP THAT MAKES A WRITE-AHEAD ROW SURVIVABLE.
#
# ContestsController#finalize saves the Contest row as `pending` BEFORE it
# broadcasts create_contest (PR #551). That inverted the failure mode — a crash
# now leaves a row with no money instead of money with no row — but a row with
# no money is only an improvement if something clears it. Nothing did. This is
# that something, and these are the four verdicts it can reach.
#
# THE ASYMMETRY THAT DRIVES EVERY TEST BELOW: promoting the wrong row costs a
# contest that shows up early. DELETING the wrong row destroys the only Rails
# record of a funded on-chain contest and re-creates, by hand, the exact
# unreachable strand PR #551 removed. So every test here is really asking one
# question — under what evidence is a delete allowed? — and the answer is: an
# on-chain read that positively returned "no account", and nothing else.
class Contests::PendingReconcilerTest < ActiveSupport::TestCase
  setup do
    @slate = slates(:one)
    @creator = User.create!(
      name: "Strand Creator", username: "strand_creator", role: :viewer,
      email: "strand_creator@mcritchie.studio"
    )
  end

  # FakeVault#contest_pda returns ["cpda-<slug>", 254] and the production code
  # base58-encodes it, so the identity stub below makes the derived value
  # "cpda-<slug>" — the same shape FakeVault's other contest helpers use.
  def with_pda_encoding
    Solana::Keypair.stub :encode_base58, ->(s) { s.is_a?(String) ? s : s.to_s } do
      yield
    end
  end

  def pending_contest(slug:, created_at: 30.minutes.ago, pda: nil, signature: nil, flagged_at: nil)
    Contest.create!(
      name: slug.titleize, slug: slug, slate: @slate, contest_type: "tiny",
      status: :pending, entry_fee_cents: 100, max_entries: 10, user: @creator,
      onchain_contest_id: pda.nil? ? "cpda-#{slug}" : pda,
      onchain_tx_signature: signature,
      onchain_reconcile_flagged_at: flagged_at,
      created_at: created_at
    ).tap { |c| c.update_column(:created_at, created_at) }
  end

  # A vault whose chain HAS the contest account at the derived PDA.
  def vault_with_pda(slug)
    FakeVault.new(account_infos: { "cpda-#{slug}" => { "value" => { "data" => ["", "base64"] } } })
  end

  # A vault whose chain has nothing anywhere — get_account_info returns nil.
  def vault_without_pda
    FakeVault.new(account_infos: {})
  end

  # ───────────────────────────────────────────────────────────────────────────
  # PROMOTE — the PDA exists, so the money moved
  # ───────────────────────────────────────────────────────────────────────────

  test "an aged pending row whose PDA EXISTS is promoted to open" do
    contest = pending_contest(slug: "strand-promoted", signature: "BroadcastSig")

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_with_pda("strand-promoted"))
    end

    assert_equal "open", contest.reload.status
    assert_equal 1, stats[:promoted]
  end

  # The load-bearing distinction from a balance check. turf-vault's
  # create_contest validation #5 accepts `any_fee_set || prize_pool > 0`, so a
  # fee-charging contest with a ZERO prize pool is legal on chain. A reconciler
  # that required a positive pool would DELETE it — destroying the row for a
  # real, funded, entry-taking contest. FakeVault#read_contest returns no
  # prize-pool key at all, which stands in for both "zero pool" and "pool
  # unreadable"; neither may change the verdict.
  test "a PDA that exists is promoted even when no prize pool can be read" do
    contest = pending_contest(slug: "strand-zero-pool")

    with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_with_pda("strand-zero-pool"))
    end

    assert_equal "open", contest.reload.status,
      "existence is the funding proof — create_contest inits the account and transfers " \
      "the pool in ONE atomic instruction, and a zero pool is legal"
  end

  # retire-nonce-contest-prepare: an in-process adopt of an uncertain
  # server-funded create (Contest#create_onchain_with_rollback!) passes the
  # status ITS caller asked for. The reconciler used to promote to `open`
  # regardless, and the model put the requested status back afterwards.
  test "an adopt keeps the status the caller asked for, not always open" do
    contest = pending_contest(slug: "strand-adopt-as", signature: "BroadcastSig")

    verdict = with_pda_encoding do
      Contests::PendingReconciler.new(vault: vault_with_pda("strand-adopt-as"))
                                 .reconcile(contest, cutoff: Time.current, adopt_as: "pending")
    end

    assert_equal :promoted, verdict, "the PDA is present, so the create is adopted"
    assert_equal "pending", contest.reload.status, "adopted with the requested status, not `open`"
  end

  test "CONTROL — with no requested status an adopt promotes to open" do
    contest = pending_contest(slug: "strand-adopt-default", signature: "BroadcastSig")

    verdict = with_pda_encoding do
      Contests::PendingReconciler.new(vault: vault_with_pda("strand-adopt-default"))
                                 .reconcile(contest, cutoff: Time.current)
    end

    assert_equal :promoted, verdict
    assert_equal "open", contest.reload.status
  end

  # ───────────────────────────────────────────────────────────────────────────
  # DELETE — no PDA, no signature: nothing ever happened
  # ───────────────────────────────────────────────────────────────────────────

  test "an aged pending row whose PDA is ABSENT is deleted, releasing the slug" do
    pending_contest(slug: "strand-deleted")

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_without_pda)
    end

    assert_nil Contest.find_by(slug: "strand-deleted"),
      "no PDA means no broadcast landed, so the row is pure slug squat"
    assert_equal 1, stats[:deleted]
  end

  # THE RACE THE DELETE USED TO LOSE. A row with a PDA and no signature has no
  # send to ask the chain about, so the sweep deletes it on "no account". A
  # finalize stalled past the ten-minute gate stamps its signature and sends
  # AFTER this sweep read the row and BEFORE it deletes. The delete then ran
  # on the copy read before the stamp, and a funded contest lost its only row.
  #
  # Played here inside the account read, the last moment before the delete:
  # the row gains a signature exactly as ContestsController#finalize's
  # write-ahead stamp writes it. The delete re-reads the row under its lock,
  # finds a send it has not judged, and leaves it.
  test "a row that gains a signature between the chain read and the delete is NOT deleted" do
    contest = pending_contest(slug: "strand-raced")
    stamp = lambda do |_commitment|
      Contest.where(id: contest.id).update_all(onchain_tx_signature: "StalledFinalizeSig", updated_at: Time.current)
      nil # the account does not exist yet: the wire has only just left
    end

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes,
                                      vault: FakeVault.new(account_infos: { "cpda-strand-raced" => stamp }))
    end

    survivor = Contest.find_by(slug: "strand-raced")
    assert survivor, "the sweep deleted a row a send had just been stamped on"
    assert_equal "StalledFinalizeSig", survivor.onchain_tx_signature
    assert_equal "pending", survivor.status
    assert_equal 1, stats[:skipped]
    assert_equal 0, stats[:deleted]
  end

  # The same race from the other side: the row is promoted by someone else
  # (the finalize that owns it) between the read and the delete.
  test "a row promoted between the chain read and the delete is NOT deleted" do
    contest = pending_contest(slug: "strand-promoted-late")
    promote = lambda do |_commitment|
      Contest.where(id: contest.id).update_all(status: "open")
      nil
    end

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes,
                                      vault: FakeVault.new(account_infos: { "cpda-strand-promoted-late" => promote }))
    end

    assert_equal "open", Contest.find_by(slug: "strand-promoted-late")&.status
    assert_equal 1, stats[:skipped]
  end

  test "the deleted row's slug is free for a fresh create" do
    pending_contest(slug: "strand-reusable")

    with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_without_pda)
    end

    # The user-visible point of the whole sweep: the retry that was refused with
    # "already exists" can now proceed. `slug` is uniquely indexed, so this save
    # is itself the proof the lockout is gone.
    reused = Contest.new(
      name: "Strand Reusable", slug: "strand-reusable", slate: @slate, contest_type: "tiny",
      status: :open, entry_fee_cents: 100, max_entries: 10, user: @creator
    )
    reused.skip_onchain_callback = true
    assert reused.save, reused.errors.full_messages.join(", ")
  end

  # ───────────────────────────────────────────────────────────────────────────
  # NEVER DELETE — the cases where absence is not enough
  # ───────────────────────────────────────────────────────────────────────────

  # THE TEST THIS FILE EXISTS FOR. An RPC fault and an empty account both look
  # like "I could not find it", and one of them must never delete. If
  # get_account_info's exception were folded into "absent" — the way
  # Entries::OnchainReconciler folds it, safely, because its consequence is a
  # skip — then a mainnet rate limit would destroy every pending row in one
  # sweep, including funded ones.
  test "an RPC FAULT never deletes — it is not evidence of absence" do
    contest = pending_contest(slug: "strand-rpc-down")
    vault = FakeVault.new(account_info_raises: true)

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault)
    end

    assert Contest.exists?(slug: "strand-rpc-down"), "an unreadable chain must never delete a row"
    assert_equal "pending", contest.reload.status
    assert_nil contest.onchain_reconcile_flagged_at, "a transient fault is not an anomaly to page a human about"
    assert_equal 1, stats[:skipped]
  end

  # ───────────────────────────────────────────────────────────────────────────
  # PDA ABSENT, SIGNATURE RECORDED — ask the chain about the signature
  # (contest-create-checks-before-delete). Deleted only on a confirmed miss.
  # ───────────────────────────────────────────────────────────────────────────

  # A signed row whose last write (the signature stamp) was `stamped_at`.
  def signed_contest(slug, stamped_at: 30.minutes.ago)
    pending_contest(slug: slug, signature: "Sig-#{slug}").tap do |c|
      c.update_columns(updated_at: stamped_at)
    end
  end

  # `block_height:` is the getBlockHeight answer; nil makes the read fail.
  def vault_with_status(slug, status, block_height: nil)
    FakeVault.new(account_infos: {}, signature_statuses: { "Sig-#{slug}" => status }, block_height: block_height)
  end

  test "an absent PDA whose signature is NOT FOUND with the chain past its last valid height is a confirmed miss: deleted" do
    contest = signed_contest("strand-sig-missing")
    contest.update_columns(onchain_last_valid_block_height: 1_000)

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes,
                                      vault: vault_with_status("strand-sig-missing", nil, block_height: 1_001))
    end

    assert_not Contest.exists?(contest.id), "no PDA and a signature the chain never saw, past its last valid height"
    assert_equal 1, stats[:deleted]
  end

  # THE WALL CLOCK DELETES NOTHING. A delete destroys the only Rails record
  # of a create that may still land.
  test "a signature NOT FOUND long past the window is left pending while the chain has not proved it dead" do
    contest = signed_contest("strand-sig-silent")
    contest.update_columns(onchain_last_valid_block_height: 1_000)

    [nil, 999, 1_000].each do |height|
      stats = with_pda_encoding do
        Contests::PendingReconciler.run(older_than: 10.minutes,
                                        vault: vault_with_status("strand-sig-silent", nil, block_height: height))
      end

      assert_equal "pending", contest.reload.status, "block height #{height.inspect}"
      assert_equal 1, stats[:skipped], "block height #{height.inspect}"
    end
  end

  test "a row with no recorded height is given one by the sweep, and is deleted only by a later sweep past it" do
    contest = signed_contest("strand-sig-legacy")

    first = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes,
                                      vault: vault_with_status("strand-sig-legacy", nil, block_height: 5_000))
    end
    ceiling = 5_000 + OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS + OnchainSendVerdict::BLOCKHASH_CEILING_MARGIN
    assert_equal 1, first[:skipped]
    assert_equal ceiling, contest.reload.onchain_last_valid_block_height

    second = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes,
                                      vault: vault_with_status("strand-sig-legacy", nil, block_height: ceiling + 1))
    end
    assert_equal 1, second[:deleted]
  end

  test "an error seen only at processed deletes nothing" do
    contest = signed_contest("strand-sig-forked")
    contest.update_columns(onchain_last_valid_block_height: 1_000)
    status = { "err" => { "InstructionError" => [0, { "Custom" => 1 }] }, "confirmationStatus" => "processed" }

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes,
                                      vault: vault_with_status("strand-sig-forked", status, block_height: 9_999))
    end

    assert_equal "pending", contest.reload.status
    assert_equal 1, stats[:skipped]
  end

  test "a new create signature clears the earlier wire's ceiling" do
    contest = signed_contest("strand-sig-restamped")
    contest.update_columns(onchain_last_valid_block_height: 1_000)

    contest.update!(onchain_tx_signature: "A-Newer-Create-Signature")

    assert_nil contest.reload.onchain_last_valid_block_height
  end

  test "an absent PDA whose signature FAILED on chain is deleted — the create cannot have landed" do
    contest = signed_contest("strand-sig-failed")
    status = { "err" => { "InstructionError" => [0, { "Custom" => 1 }] }, "confirmationStatus" => "finalized" }

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_with_status("strand-sig-failed", status))
    end

    assert_not Contest.exists?(contest.id)
    assert_equal 1, stats[:deleted]
  end

  test "a signature NOT FOUND inside its blockhash window is left pending — it may still land" do
    contest = signed_contest("strand-sig-young", stamped_at: 1.minute.ago)

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_with_status("strand-sig-young", nil))
    end

    assert_equal "pending", contest.reload.status, "the window is anchored on the stamp, not on created_at"
    assert_nil contest.onchain_reconcile_flagged_at
    assert_equal 1, stats[:skipped]
  end

  test "a signature that LANDED while the PDA reads absent is FLAGGED, never deleted" do
    contest = signed_contest("strand-sig-landed")
    status = { "err" => nil, "confirmationStatus" => "finalized" }

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_with_status("strand-sig-landed", status))
    end

    assert Contest.exists?(contest.id)
    assert_equal 1, stats[:flagged]
    log = ErrorLog.where(target_type: "Contest", target_id: contest.id).last
    assert_not_nil log, "a flagged strand must be findable by the query an operator runs"
    assert_match(/Sig-strand-sig-landed LANDED/, log.message)
  end

  test "a signature lookup that FAULTS never deletes — it is not evidence of a miss" do
    contest = signed_contest("strand-sig-rpc-down")
    vault = vault_without_pda
    vault.client.define_singleton_method(:confirm_transaction) { |_sig| raise Solana::Client::RpcError, "HTTP 503" }

    stats = with_pda_encoding { Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault) }

    assert Contest.exists?(contest.id)
    assert_equal "pending", contest.reload.status
    assert_equal 1, stats[:skipped]
  end

  test "a stored PDA that does not match the slug is FLAGGED, never deleted" do
    contest = pending_contest(slug: "strand-mismatch", pda: "cpda-some-other-contest")

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_without_pda)
    end

    assert Contest.exists?(slug: "strand-mismatch"),
      "when the identity is broken, 'absent' describes an address we cannot attribute to this row"
    assert_equal 1, stats[:flagged]
    assert_not_nil contest.reload.onchain_reconcile_flagged_at
  end

  test "a pending row with NO pda at all is flagged rather than guessed about" do
    contest = pending_contest(slug: "strand-no-pda", pda: "")
    contest.update_column(:onchain_contest_id, nil)

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_without_pda)
    end

    assert Contest.exists?(slug: "strand-no-pda")
    assert_equal 1, stats[:flagged]
  end

  # Both associations are `dependent: :destroy`, so a delete would take real
  # rows with it. A pending contest should have neither — which is exactly why
  # having one means a human should look before anything is removed.
  test "an absent PDA on a row with dependent entries is FLAGGED, never deleted" do
    contest = pending_contest(slug: "strand-has-entry")
    Entry.create!(contest: contest, user: @creator, status: :cart)

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_without_pda)
    end

    assert Contest.exists?(slug: "strand-has-entry")
    assert_equal 1, stats[:flagged]
  end

  # landing_pages.contest_id is `on_delete: :nullify`, so a delete here would NOT
  # fail — it would quietly leave the landing page pointing at nothing. That
  # quietness is the reason to check it: an admin can attach one to a pending
  # contest today (Admin::LandingPagesController#load_contests lists every
  # status), and an automatic delete should not silently undo that.
  test "an absent PDA on a row with a landing page is FLAGGED, never deleted" do
    contest = pending_contest(slug: "strand-has-landing")
    LandingPage.create!(name: "Strand Funnel", slug: "strand-funnel", contest: contest)

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_without_pda)
    end

    assert Contest.exists?(slug: "strand-has-landing")
    assert_equal 1, stats[:flagged]
    log = ErrorLog.where(target_type: "Contest", target_id: contest.id).last
    assert_match(/1 landing pages/, log.message, "the alert must name what would have been orphaned")
  end

  # ───────────────────────────────────────────────────────────────────────────
  # THE AGE GATE — an in-flight finalize is not a strand
  # ───────────────────────────────────────────────────────────────────────────

  # A finalize sitting between its write-ahead save and its promote is
  # indistinguishable by inspection from a strand. Deleting a live one would
  # make the running request broadcast against a row that no longer exists —
  # precisely the failure PR #551 removed.
  test "a row younger than the threshold is left completely alone" do
    contest = pending_contest(slug: "strand-in-flight", created_at: 30.seconds.ago)

    stats = with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_without_pda)
    end

    assert Contest.exists?(slug: "strand-in-flight")
    assert_equal "pending", contest.reload.status
    assert_equal 0, stats.values.sum, "a young row must not even be examined"
  end

  # The age gate is re-checked inside #reconcile, not only in the sweep scope,
  # so calling the service directly on one contest cannot bypass it.
  test "reconciling a young row DIRECTLY still refuses" do
    contest = pending_contest(slug: "strand-direct-young", created_at: 10.seconds.ago)

    result = with_pda_encoding { Contests::PendingReconciler.reconcile(contest, vault: vault_without_pda) }

    assert_equal :skipped, result
    assert Contest.exists?(slug: "strand-direct-young")
  end

  # ───────────────────────────────────────────────────────────────────────────
  # SCOPE + IDEMPOTENCY
  # ───────────────────────────────────────────────────────────────────────────

  test "open and settled contests are never touched" do
    open_contest = contests(:one)
    open_status = open_contest.status

    with_pda_encoding do
      Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_without_pda)
    end

    assert Contest.exists?(open_contest.id)
    assert_equal open_status, open_contest.reload.status
  end

  # Without this the flagged row re-files an identical ErrorLog every 15 minutes
  # until the alert that matters is buried in its own repeats.
  test "an already-flagged row is skipped and does not re-alert" do
    contest = pending_contest(slug: "strand-already-flagged", signature: "Sig", flagged_at: 1.hour.ago)
    # Read the stored value rather than recomputing `1.hour.ago` at assert time —
    # the two differ by however long the sweep took.
    stamped_at = contest.reload.onchain_reconcile_flagged_at

    assert_no_difference -> { ErrorLog.count } do
      with_pda_encoding do
        Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault_without_pda)
      end
    end

    assert Contest.exists?(slug: "strand-already-flagged")
    assert_equal stamped_at.to_i, contest.reload.onchain_reconcile_flagged_at.to_i,
      "an already-flagged row must not be re-stamped"
  end

  test "a second sweep after a promote is a no-op" do
    pending_contest(slug: "strand-twice")
    vault = vault_with_pda("strand-twice")

    with_pda_encoding { Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault) }
    stats = with_pda_encoding { Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault) }

    assert_equal 0, stats.values.sum
    assert_equal "open", Contest.find_by(slug: "strand-twice").status
  end

  # ───────────────────────────────────────────────────────────────────────────
  # THE GUARDRAIL — read-only on chain
  # ───────────────────────────────────────────────────────────────────────────

  test "the sweep never signs, broadcasts, or transfers" do
    pending_contest(slug: "strand-readonly-a")
    pending_contest(slug: "strand-readonly-b", signature: "Sig")
    vault = vault_with_pda("strand-readonly-a")

    with_pda_encoding { Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault) }

    assert_empty vault.create_cosign_broadcast_calls, "the reconciler must never broadcast create_contest"
    assert_empty vault.transfer_calls, "the reconciler must never move money"
    assert_empty vault.mint_calls, "the reconciler must never mint"
    assert_empty vault.client.sent_transactions, "the reconciler must never send a transaction"
  end

  # A fault inside one contest must not abort the sweep or escape unlogged.
  test "a fault on one row is logged and the sweep continues" do
    pending_contest(slug: "strand-faulty")
    pending_contest(slug: "strand-healthy")

    # Raise from the PDA derivation for exactly one slug — a fault INSIDE
    # #reconcile, which is where the per-row rescue has to hold.
    vault = Class.new(FakeVault) do
      def contest_pda(contest_slug)
        raise StandardError, "simulated derivation fault" if contest_slug == "strand-faulty"

        super
      end
    end.new(account_infos: { "cpda-strand-healthy" => { "value" => { "data" => ["", "base64"] } } })

    stats = with_pda_encoding { Contests::PendingReconciler.run(older_than: 10.minutes, vault: vault) }

    assert_equal 1, stats[:error]
    assert_equal "open", Contest.find_by(slug: "strand-healthy").status,
      "the sweep must not abort on one bad row"
    faulty = Contest.find_by(slug: "strand-faulty")
    assert_not_nil faulty, "a row that errored must be left for the next sweep, not deleted"
    assert ErrorLog.where(target_type: "Contest", target_id: faulty.id).exists?,
      "a swallowed fault must still be findable against the row it happened on"
  end
end

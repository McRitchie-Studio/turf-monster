class ContestsController < ApplicationController
  # Solana::SessionAuth is NOT included any more. Its one export is
  # verify_solana_signature!, and #enter's unreachable signature branch was this
  # controller's only caller. `onchain_session?` — still used all over this file
  # — comes from ApplicationController, not the concern, so the two are
  # unrelated despite reading alike.
  include DbSpanTracing

  skip_before_action :require_authentication, only: [:index, :show, :contest, :my, :leaderboard_poll, :live]
  # Observability for the latency tail (fix-turf-latency-tail): attribute the
  # DB wall time on the two hot paths — /contests (the lobby, #index) and the contest
  # show page — to connect vs execute. No-op-safe; DB_SPAN_TRACE=0 disables.
  around_action :trace_db_span, only: [:index, :show, :contest]
  before_action :set_contest, only: [:show, :contest, :admin, :edit, :update, :update_banner, :toggle_selection, :enter, :check_funding, :clear_picks, :grade, :fill, :lock, :prepare_lock_time, :confirm_lock_time, :prepare_conclusion_time, :confirm_conclusion_time, :jump, :simulate_game, :simulate_batch, :reset, :close_onchain, :cancel_onchain, :prepare_entry, :discard_prepared_entry, :recover_pending_entry, :entry_payment_status, :confirm_onchain_entry, :confirm_onchain_contest, :leaderboard_poll, :live]
  before_action :require_admin, only: [:new, :create, :rebuild_create_tx, :finalize, :admin, :edit, :update, :update_banner, :generator, :generate_bundle, :finalize_bundle, :grade, :fill, :lock, :prepare_lock_time, :confirm_lock_time, :prepare_conclusion_time, :confirm_conclusion_time, :jump, :simulate_game, :simulate_batch, :reset, :close_onchain, :cancel_onchain, :confirm_onchain_contest]
  before_action :require_geo_allowed, only: [:toggle_selection, :enter, :prepare_entry]
  # B4 / OPSEC-048: frozen accounts can browse but cannot spend or enter.
  before_action :require_unfrozen_account, only: [:enter, :prepare_entry, :confirm_onchain_entry, :toggle_selection]
  # A retired-format contest is a closed record: it reads, and nothing enters,
  # picks, grades or rehearses on it. Edit, banner and the on-chain close and
  # cancel stay open so an operator can still tidy the record.
  RETIRED_FORMAT_WRITES = %i[toggle_selection enter check_funding clear_picks grade fill lock prepare_lock_time confirm_lock_time prepare_conclusion_time confirm_conclusion_time jump simulate_game simulate_batch reset prepare_entry discard_prepared_entry recover_pending_entry confirm_onchain_entry confirm_onchain_contest].freeze
  before_action :refuse_retired_format, only: RETIRED_FORMAT_WRITES
  # A contest cancelled on chain still reads open; grading it would pay twice (Contest#grade!).
  before_action :refuse_cancelled_grade, only: %i[grade jump]

  # The contest test actions write random scores into SHARED games rows, settle,
  # mint comped entries or destroy entries. They answer only while
  # ENABLE_TEST_SCAFFOLDING is on (AppFlags.test_scaffolding?), and never where
  # real money could move or be decided, whatever the flag says
  # (Contest#test_action_refusal). On live production they refuse whatever the
  # flag says unless TEST_SCAFFOLDING_OVERRIDE names a reason
  # (AppFlags.test_scaffolding_permitted?). The flag is the switch; the
  # environment and the money check are the floor.
  TEST_ACTIONS = %i[jump simulate_game simulate_batch fill reset].freeze
  TEST_ACTIONS_OFF_MESSAGE = "Test actions are off: ENABLE_TEST_SCAFFOLDING is not set on this app.".freeze
  TEST_ACTIONS_PRODUCTION_MESSAGE = "Test actions are refused on live production without TEST_SCAFFOLDING_OVERRIDE.".freeze
  TEST_ACTION_REFUSALS = {
    onchain: "Test actions are refused on an on-chain contest.",
    paid: "Test actions are refused on a contest with paid on-chain entries.",
    shared_games: "Test actions are refused: this contest shares games with an on-chain or paid contest."
  }.freeze
  before_action :refuse_test_action, only: TEST_ACTIONS

  # The contests page is three bands, and each one answers a different question:
  #
  #   1. the featured rail  — what can I play right now?  (Contest.featured_order)
  #   2. My Contests        — where do I stand?           (@my_contests)
  #   3. All Contests       — the full list.              (@contests)
  #
  # All three read the SAME loaded array, so the page stays the handful of
  # queries below however many bands render it.
  def index
    @contests = Contest.listed
                       .includes(:slate).with_attached_contest_image
                       .order(created_at: :desc).to_a
    # One grouped query for confirmed entry counts — avoids a per-card / per-row
    # N+1 across the featured rail + both tables.
    @entry_counts = Entry.confirmed.where(contest_id: @contests.map(&:id)).group(:contest_id).count
    # "My Contests" = contests the viewer has entered. Filter the already-loaded
    # list in Ruby so there's no extra Contest query.
    @entered_contest_ids = (logged_in? ? current_user.entries.confirmed.distinct.pluck(:contest_id) : []).to_set
    # SETTLED CONTESTS STAY IN THIS LIST. My Contests is the band that reports
    # how a contest ENDED — the Won / Complete badge and the amount won only
    # exist for a finished contest — so it deliberately does not inherit the
    # All Contests table's hide-settled default.
    @my_contests = @contests.select { |c| @entered_contest_ids.include?(c.id) }
    @featured_contests = Contest.featured_order(@contests)
    load_my_contest_totals
  end

  # The two per-viewer numbers My Contests reports, each one grouped query over
  # this viewer's own confirmed entries:
  #
  #   @my_entry_counts — how many entries I hold, which is what the card sash
  #                      says ("Entered" at one, "3 Entries" above that). NOT
  #                      @entry_counts, which is every entrant's.
  #   @my_payout_cents — what I won, summed across those entries. Contest#grade!
  #                      writes payout_cents and then flips the contest to
  #                      settled in the same transaction, so a settled contest
  #                      always has its final number here and an unsettled one
  #                      always reads zero.
  #
  # Both default to empty for a signed-out reader, whose My Contests band does
  # not render at all.
  def load_my_contest_totals
    unless logged_in?
      @my_entry_counts = {}
      @my_payout_cents = {}
      return
    end

    mine = current_user.entries.confirmed.where(contest_id: @my_contests.map(&:id))
    @my_entry_counts = mine.group(:contest_id).count
    @my_payout_cents = mine.group(:contest_id).sum(:payout_cents)
  end
  private :load_my_contest_totals

  def my
    @contests = Contest.listed.order(created_at: :desc)
    if logged_in?
      @my_entries = current_user.entries.confirmed.includes(:contest, selections: { slate_matchup: [:team, :opponent_team] }).group_by(&:contest_id)
    else
      @my_entries = {}
    end
  end

  def new
    # Pre-fill from query params (used by the contest generator matrix at /contests/generator).
    # Validates contest_type against FORMATS so an invalid query string can't poison the form.
    requested_type = params[:contest_type].presence
    contest_type = Contest.selectable_formats.key?(requested_type) ? requested_type : "medium"

    @contest = Contest.new(contest_type: contest_type)
    @slates_for_contest = contest_slate_options
    if params[:slate_id].present? && (prefilled_slate = Slate.find_by(id: params[:slate_id]))
      @contest.slate_id = prefilled_slate.id
      @default_sport = sport_for_slate(prefilled_slate)
    end
    @contest.slate ||= @slates_for_contest.first
    @contest.starts_at ||= default_start_for_slate(@contest.slate)
    @contest.season_id ||= SeasonConfig.current_season_id
    @season_options = onchain_season_options_for_form
  end

  # Admin matrix view: slates × contest types. Each cell shows how many
  # contests of that combo exist, and clicks through to /contests/new
  # pre-filled with that slate + tier. Makes it visually obvious which
  # slate/tier combinations are missing contests.
  def generator
    @slates = contest_slate_options
    @contest_counts = Contest.group(:slate_id, :contest_type).count   # → {[slate_id, "medium"] => 2, ...}
    @contests_by_cell = Contest.includes(:entries).order(created_at: :desc).group_by { |c| [c.slate_id, c.contest_type] }
  end

  # Phantom-driven provisioning of a curated contest + landing-page bundle.
  # Mirrors #create / #finalize: server builds a partially-signed create_contest
  # TX (admin pays rent, operator's Phantom signs the prize-pool USDC transfer),
  # client signs + broadcasts, then POST /contests/finalize_bundle persists the
  # Contest + LandingPage. Server-funded path (ContestBundle.generate!) needs
  # SOLANA_ADMIN_KEY and only runs locally / from Rails console.
  def generate_bundle
    return render_create_error("Phantom wallet required to provision bundles") unless current_user.phantom_wallet?
    return render_create_error("Unknown bundle: #{params[:key].inspect}") unless ContestBundle::ALL.key?(params[:key])

    contest = ContestBundle.build_unpersisted_contest(params[:key], current_user)
    if (err = onchain_create_precheck(contest, current_user))
      return render_create_error(err)
    end

    vault  = Solana::Vault.new
    # ADMIN SLOT EMPTY, like #create and every other money path here. It used to
    # be admin-signed so the BROWSER could broadcast — which is exactly the half
    # that cannot run on the redirect transport, where the finalize POST is made
    # by studio-engine's callback document and no solanaWeb3 is loaded. The
    # server broadcasts now (see #finalize_bundle), so the wallet's job is to
    # SIGN and hand the bytes back.
    result = vault.build_create_contest(
      current_user.web3_solana_address,
      contest.slug,
      **contest.onchain_params,
      admin_signs: false
    )

    render json: {
      success:       true,
      serialized_tx: result[:serialized_tx],
      contest_pda:   result[:contest_pda],
      slug:          contest.slug,
      params_token:  sign_bundle_payload(params[:key], contest, current_user)
    }
  rescue StandardError => e
    Rails.logger.error("[ContestsController#generate_bundle] #{e.class}: #{e.message}")
    capture_unlogged(e)
    render_create_error(e.message)
  end

  # WRITE-AHEAD IS NOT AVAILABLE HERE, so the order is stated instead:
  #
  #   1. verify the token, the PDA, and that the signed wire IS this bundle's
  #      create_contest — before a lamport moves
  #   2. cosign + broadcast   the operator's prize-pool USDC moves into the vault
  #   3. log the signature    immediately, at ERROR level, before anything that
  #                           can raise — it is the only off-chain evidence
  #                           tying this request to the on-chain effect
  #   4. verify the read-back (OPSEC-010)
  #   5. persist              Contest + LandingPage, carrying that signature
  #
  # THE SERVER BROADCASTS NOW. It used to be the BROWSER: contests/generator
  # called sendRawTransaction then confirmTransaction itself and POSTed only the
  # resulting signature, so every line of this action was already post-spend.
  # That cannot work on the redirect transport — the document that would have
  # broadcast is destroyed while the wallet signs, and studio-engine's callback
  # page loads no solanaWeb3 — so #generate_bundle now leaves the admin slot
  # EMPTY and the cosign happens here, exactly as it does in #finalize.
  #
  # WHAT THAT BUYS BESIDES MOBILE: this path now judges the wire against a
  # Solana::Cosign::Expectation, which it never did. The server used to co-sign
  # nothing and verify the signature after the fact; now a wire that is not this
  # bundle's create_contest is refused BEFORE the broadcast.
  #
  # WHAT IT STILL COSTS, said plainly rather than left to be discovered: steps 4
  # and 5 can raise after the money has moved, which strands a funded PDA with no
  # Contest row. That window existed before this change too (the client
  # broadcast, then POSTed). The ERROR log at step 3 is what makes such a strand
  # findable by slug and signature; the flow is idempotent by slug, so re-running
  # the provision after a strand reconciles rather than double-charges — the PDA
  # already exists and the second create_contest fails before spending anything.
  def finalize_bundle
    payload = verify_bundle_payload(params[:params_token])
    raise "User mismatch — token was issued to a different user" unless payload[:user_id] == current_user.id
    raise "Missing signed transaction" if params[:signed_tx].blank?

    key = payload[:key]
    raise "Unknown bundle" unless ContestBundle::ALL.key?(key)

    vault = Solana::Vault.new
    ensure_onchain_season_ready!(payload[:season_id], vault: vault)

    derived_pda_b58 = Solana::Keypair.encode_base58(vault.contest_pda(payload[:slug]).first)
    raise "Contest PDA mismatch — slug=#{payload[:slug]}" unless params[:contest_pda] == derived_pda_b58

    # The spec is the server's, not the client's: `key` selects it from
    # ContestBundle::ALL, so rebuilding the draft here re-derives exactly the
    # on-chain params #generate_bundle built the transaction from. A slate whose
    # first kickoff moved in between changes lock_timestamp and this refuses,
    # which is the right answer — the operator rebuilds rather than funding a
    # contest that locks at a time nobody chose.
    draft = ContestBundle.build_unpersisted_contest(key, current_user)

    # What the server BUILT, rebuilt from the server's own draft — the same
    # inputs the deleted #assert_create_contest_cosign_safe! compared, now stated
    # once as an expectation instead of enumerated as a list of refusals.
    # Solana::Cosign::Expectation then requires the returned wire to carry
    # exactly this create_contest instruction: same accounts in the same order,
    # same data, so the fee schedule, max entries, payouts, prize pool and lock
    # timestamp are all pinned by the comparison rather than field by field.
    expectation = vault.create_contest_expectation(
      wallet_address: payload[:creator_pubkey],
      contest_slug: payload[:slug],
      onchain_params: draft.onchain_params
    )

    # ERROR level deliberately, on a success path: this line is the only record
    # of the on-chain effect until step 5 writes the row, and a strand between
    # them has to be findable in the same place an operator already looks.
    #
    # It runs in `before_send`, so the record now precedes the broadcast instead
    # of following it — a crash between the two used to lose the only evidence
    # that a contest had been funded.
    tx_signature = vault.cosign_and_broadcast_create_contest(
      params[:signed_tx],
      expectation: expectation,
      before_send: lambda { |signature|
        Rails.logger.error(
          "[ContestsController#finalize_bundle] BROADCAST key=#{key} slug=#{payload[:slug]} " \
          "pda=#{derived_pda_b58} sig=#{signature}"
        )
      }
    )

    # The operator's navbar balance is now WRONG. Busted here, immediately after
    # the broadcast rather than beside the render, because every step below can
    # raise — bust it at the render and a provision that took the money but
    # failed its read-back leaves the operator looking at a pre-spend balance
    # until the 60s TTL lapses. Both keys, not just USDC: see
    # #invalidate_wallet_balance_cache. Guarded like every other call site.
    invalidate_wallet_balance_cache if logged_in?

    verify_solana_transaction!(
      tx_signature,
      instruction: "create_contest",
      signer: payload[:creator_pubkey],
      writable: derived_pda_b58
    )

    result = ContestBundle.finalize_phantom!(key, current_user, derived_pda_b58, tx_signature,
                                             season_id: payload[:season_id])
    render json: {
      success:  true,
      redirect: generator_contests_path,
      contest:  contest_path(result[:contest]),
      landing:  landing_page_path(result[:landing_page])
    }
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    render_create_error("Invalid or expired bundle token — restart the provision flow.")
  rescue Solana::Vault::UnsafeCosignError, Solana::Cosign::WireRejected => e
    Rails.logger.warn("[ContestsController#finalize_bundle] rejected create_contest cosign: " \
                      "#{e.respond_to?(:reason) ? e.reason : e.class.name}: #{e.message}")
    render_create_error("Signed transaction did not match this bundle. Restart the provision flow and try again.")
  rescue StandardError => e
    Rails.logger.error("[ContestsController#finalize_bundle] #{e.class}: #{e.message}")
    capture_unlogged(e)
    render_create_error(e.message)
  end

  # Phantom-driven contest creation:
  #
  #   step 1: POST /contests             → #create   — build unsigned TX, no DB write
  #   step 2: client signs in Phantom    → signed wire POSTed back, not broadcast
  #   step 3: POST /contests/finalize    → #finalize — validate, admin-cosign,
  #                                           simulate, broadcast, verify, save
  #
  # Form params get signed into a token in step 1 and echoed back in step 3
  # so the server doesn't have to trust the client's re-posted values.
  ONCHAIN_CREATE_TOKEN_KEY = :onchain_contest_create
  ONCHAIN_CREATE_TOKEN_TTL = 10.minutes

  def create
    return render_create_error("Phantom wallet required to create contests") unless current_user.phantom_wallet?

    contest = build_unpersisted_contest_from_params
    unless Contest.selectable_formats.key?(contest.contest_type)
      return render_create_error("Unknown or unavailable contest format")
    end
    # A requested span that could not be assembled (a gap, or a week with no
    # slate) must REFUSE, not fall back to a shorter contest — the on-chain fees
    # and prize pool are sized for the span the operator asked for.
    if @span_slate_error.present?
      return render_create_error(@span_slate_error)
    end
    # onchain_params falls back to `lock_timestamp: 0` when no start can be
    # resolved, which would put a contest on chain that never locks. Weekly NFL
    # slates carry no game times, so this is reachable from the form — refuse it
    # rather than mint an unlockable contest.
    if contest.turf_totals? && contest.starts_in_at.blank?
      return render_create_error("Set a lock time — the selected slate has no scheduled game times.")
    end
    if (err = onchain_create_precheck(contest, current_user))
      return render_create_error(err)
    end

    vault  = Solana::Vault.new
    result = vault.build_create_contest(
      current_user.web3_solana_address,
      contest.slug,
      **contest.onchain_params,
      admin_signs: false
    )

    render json: {
      success:       true,
      serialized_tx: result[:serialized_tx],
      contest_pda:   result[:contest_pda],
      slug:          contest.slug,
      params_token:  sign_onchain_create_payload(contest, current_user, stash_contest_banner)
    }
  rescue StandardError => e
    Rails.logger.error("[ContestsController#create] #{e.class}: #{e.message}")
    capture_unlogged(e)
    render_create_error(e.message)
  end

  # Step 1.5 — re-issue the unsigned create_contest TX with a FRESH
  # blockhash immediately before the Phantom sign. The blockhash baked at
  # #create time goes stale while the user dwells in the wallet UI, which
  # surfaces as "Transaction simulation failed: Blockhash not found" /
  # silent send failures. The client calls this right before
  # provider.signTransaction so the TX that gets signed + broadcast carries
  # a current blockhash.
  #
  # The re-issue still goes through the server so the exact message bytes stay
  # bound to the signed params_token (no client-trusted form values).
  def rebuild_create_tx
    payload = verify_onchain_create_payload(params[:params_token])
    raise "User mismatch — token was issued to a different user" unless payload[:user_id] == current_user.id
    raise "Phantom wallet required to create contests" unless current_user.phantom_wallet?

    contest = build_contest_from_payload(payload)

    vault  = Solana::Vault.new
    ensure_onchain_season_ready!(contest.season_id, vault: vault)
    result = vault.build_create_contest(
      current_user.web3_solana_address,
      payload[:slug],
      **contest.onchain_params,
      admin_signs: false
    )

    render json: {
      success:       true,
      serialized_tx: result[:serialized_tx],
      contest_pda:   result[:contest_pda]
    }
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    render_create_error("Invalid or expired form token — restart the contest creation flow.")
  rescue StandardError => e
    Rails.logger.error("[ContestsController#rebuild_create_tx] #{e.class}: #{e.message}")
    capture_unlogged(e)
    render_create_error(e.message)
  end

  # WRITE-AHEAD, THEN BROADCAST, THEN PROMOTE. The order of the two writes in
  # this method is a money invariant, so it is spelled out rather than left to
  # be re-derived:
  #
  #   1. save the row   status `pending`, carrying the derived PDA
  #   2. broadcast      the creator's prize-pool USDC moves into the vault
  #   3. stamp          the signature, before anything that can raise
  #   4. verify         the read-back (OPSEC-010)
  #   5. promote        status `open`
  #   6. attach         the banner, last, and unable to fail the request
  #
  # This mirrors the ENTRY path, which has written ahead since 2026-06-05: the
  # row is created first, then the broadcast, then the signature is stamped on
  # it (see #confirm_onchain_entry and the note at :675 — "a strand is then a
  # recoverable row"). The Phantom CONTEST path was the last money path without
  # that property, and it is the one where the USER's money moves.
  #
  # WHY IT MATTERS. Every step from 2 onward can raise, and every raise lands in
  # the `rescue StandardError` below, which tells the user their contest failed.
  # Before this change the row was written at the END, so that message was a lie
  # whenever the broadcast had already succeeded: the prize pool was in the
  # vault and NOTHING outside the request knew — `tx_signature` was a local
  # variable, and Entries::OnchainReconciler is rooted in Contest rows, so a
  # funded PDA with no row is unreachable, not merely unreconciled.
  #
  # The failure mode now INVERTS. A crash leaves a row with no money (sweepable:
  # read the PDA, promote if funded, delete if not) instead of money with no row.
  #
  # `pending` + a signature means "broadcast, not yet verified" — a sweeper must
  # re-verify rather than trust that stamp. `open` is the verified state.
  def finalize
    payload = verify_onchain_create_payload(params[:params_token])
    raise "User mismatch — token was issued to a different user" unless payload[:user_id] == current_user.id

    derived_pda_b58 = Solana::Keypair.encode_base58(Solana::Vault.new.contest_pda(payload[:slug]).first)
    raise "Contest PDA mismatch — slug=#{payload[:slug]}" unless params[:contest_pda] == derived_pda_b58
    if (taken = slug_taken_message(payload[:slug]))
      raise taken
    end
    raise "Missing signed transaction" if params[:signed_tx].blank?

    # `draft` is never saved and never leaves this method — it exists only to
    # compute `onchain_params` and the season check. It is deliberately NOT
    # called `contest`: the rescue at the bottom asks `contest&.persisted?` to
    # decide what to file the ErrorLog against, and a throwaway sharing that
    # name is how that question starts returning an answer about the wrong
    # object.
    draft = build_contest_from_payload(payload)
    vault = Solana::Vault.new
    ensure_onchain_season_ready!(draft.season_id, vault: vault)

    # What the server BUILT, rebuilt from the server's own draft. See the twin in
    # #finalize_bundle for why a rebuild is the right shape for this flow.
    expectation = vault.create_contest_expectation(
      wallet_address: payload[:creator_pubkey],
      contest_slug: payload[:slug],
      onchain_params: draft.onchain_params
    )

    # STEP 1 — the write-ahead row, before a single lamport moves. Everything
    # this record needs is already known: `derived_pda_b58` was computed at the
    # top of the method, and only the signature has to wait for the broadcast.
    # Saving here also moves the column-level failures (`coming_soon` NOT NULL,
    # slug format, the season default) to BEFORE the money instead of after it.
    contest = build_pending_contest(payload, derived_pda_b58)
    contest.save!

    # STEP 2 — the creator's prize pool moves. Past this line the money is real
    # whatever else happens.
    #
    # STEP 3 MOVED INSIDE STEP 2, which is the point of `before_send`. The
    # signature is stamped on the write-ahead row BEFORE the bytes leave, not
    # after: it is the only off-chain evidence tying this request to the
    # on-chain effect, and it used to be written on the line AFTER the
    # broadcast, where a crash lost it. The row stays `pending` — broadcast is
    # not verification — and if this UPDATE raises, nothing is sent.
    tx_signature = vault.cosign_and_broadcast_create_contest(
      params[:signed_tx],
      expectation: expectation,
      before_send: ->(signature) { stamp_create_signature!(contest, signature) }
    )

    # STEP 3b — the creator's navbar balance is now WRONG, so drop it here,
    # immediately after the broadcast rather than beside the render. The pill is
    # served cache-first on a 60s TTL, and every step below this one can raise:
    # bust it at the render and a contest that took the money but failed its
    # read-back leaves the creator looking at their pre-spend balance until the
    # TTL lapses. That is the bug this fixes, measured on QA 2026-09-07 — a $45
    # prize pool left the wallet and the navbar held $1284 until a manual
    # refresh read the true $1239.
    #
    # Both keys, not just USDC: see #invalidate_wallet_balance_cache. Guarded
    # like the call in #confirm_onchain_contest because #invalidate_*
    # dereferences current_user for the key.
    invalidate_wallet_balance_cache if logged_in?

    # STEP 4 — OPSEC-010: assert the broadcast tx is the create_contest IX
    # targeting THIS PDA, signed by the original creator from the server-issued
    # token.
    verify_solana_transaction!(
      tx_signature,
      instruction: "create_contest",
      signer: payload[:creator_pubkey],
      writable: derived_pda_b58
    )

    # STEP 5 — verified. Publish it.
    contest.update!(status: :open)

    # STEP 6 — the banner LAST, and unable to fail the request. This is an S3
    # upload of a user-supplied file: the widest failure window in the method
    # and the one least worth a contest over. Between the broadcast and the
    # promote it could strand a funded contest at `pending`; after the promote
    # the worst it can cost is a missing image on a contest that exists, is
    # funded, and is live. Logged, never raised.
    attach_contest_banner(contest, payload[:contest_image_id])

    render json: { success: true, redirect: contest_path(contest), slug: contest.slug }
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    render_create_error("Invalid or expired form token — restart the contest creation flow.")
  rescue Solana::Vault::UnsafeCosignError, Solana::Cosign::WireRejected => e
    Rails.logger.warn("[ContestsController#finalize] rejected create_contest cosign: " \
                      "#{e.respond_to?(:reason) ? e.reason : e.class.name}: #{e.message}")
    render_create_error("Signed transaction did not match this contest request. Rebuild the transaction and try again.")
  rescue StandardError => e
    Rails.logger.error("[ContestsController#finalize] #{e.class}: #{e.message}")
    # `target:` is what makes this log FINDABLE. It does not decide whether a
    # log exists — an earlier version of this comment said it did, and that was
    # wrong. capture_unlogged calls create_error_log, which is
    # `ErrorLog.capture!` (studio-engine error_handling.rb:180-182), and capture!
    # ends in `create!`. A row is written unconditionally, target or no target;
    # the trailing `log.save! if target || parent` only persists the ASSOCIATION
    # that was just assigned.
    #
    # So the old defect was not a missing log. It was an ORPHANED one: written
    # with target_type and target_id nil, and therefore invisible to
    # `ErrorLog.where(target_type: "Contest", target_id: …)` — the query an
    # operator actually runs when a contest goes wrong. It sat in the table
    # indistinguishable from every other context-free row. Now a strand files
    # against the exact row an operator has to repair, and
    # Contests::PendingReconciler is what repairs it.
    capture_unlogged(e, target: contest&.persisted? ? contest : nil)
    render_create_error(e.message)
  end

  def edit
  end

  def update
    rescue_and_log(target: @contest) do
      @contest.assign_attributes(contest_update_params)

      # THE LOCK TIME IS NO LONGER THE SERVER'S TO MOVE. This used to save
      # first and then mirror the new starts_at onto the chain with
      # Solana::Vault#set_contest_lock_time — the always-online admin key
      # signing alone, 1-of-3. The program escalates to two signatures only
      # AFTER a deadline has PASSED, so that one key could push a 1pm lock out
      # to 4pm at 12:59 and then enter at 3pm with three hours of real-world
      # results already known. #prepare_lock_time → #confirm_lock_time puts the
      # operator's own Phantom in the authority slot instead and leaves the bot
      # as fee payer; every Lock button in app/views/contests already calls it.
      #
      # REFUSED, NOT SILENTLY SKIPPED. Dropping the broadcast while keeping the
      # save would leave the DB claiming a lock the chain does not enforce — a
      # page reading "locked" while enter_contest still accepts entries. That is
      # the lie in the direction that costs money, so the edit stops here and
      # names the flow that can move the lock.
      #
      # BEFORE the save, not after: nothing wraps this action in a transaction,
      # so a refusal raised after `update!` would leave the row already moved
      # with no chain write to match it.
      #
      # `onchain_verified?`, NOT `onchain?`: a stranded `pending` row carries a
      # derived PDA that was never initialized (see Contest#onchain_verified?),
      # so it has no on-chain lock to contradict and stays freely editable here.
      # The same predicate used to keep the broadcast off that empty address.
      if @contest.onchain_verified? && lock_time_moved?(@contest)
        raise "This contest's lock time lives on chain. Change it with the " \
              "Phantom-signed Lock button on the contest page."
      end

      @contest.save!
      redirect_to contests_path, notice: "Contest updated."
    end
  rescue StandardError => e
    # The refusal above is the whole point of this screen re-rendering, and it
    # is not an ActiveRecord error, so @contest.errors cannot carry it. Without
    # this the admin got a bare 422 edit page and no reason.
    flash.now[:alert] = e.message
    render :edit, status: :unprocessable_entity
  end

  # Admin "Update banner" flow — swap just the contest's hero image. The admin
  # frames the image in the shared crop-photo modal (imageUploadHost +
  # cropPhotoModal, same cropper as the avatar) and the persistent uploader host
  # POSTs the cropped PNG here. Responds with a Turbo Stream that replaces
  # #contest-banner-preview on the edit screen. (A bad file 422s, but the crop
  # always yields a valid PNG, so that path is defensive — the picker has an
  # accept filter too.)
  def update_banner
    rescue_and_log(target: @contest) do
      file = params.dig(:contest, :contest_image)

      if valid_image?(file)
        @contest.contest_image.attach(file)
        respond_to do |format|
          # The crop modal saves immediately; refresh the preview on the edit
          # screen (the only caller). The contest show-page hero picks up the
          # new banner on its next full render.
          format.turbo_stream do
            render turbo_stream: turbo_stream.replace("contest-banner-preview", partial: "contests/banner_preview")
          end
          format.html { redirect_to edit_contest_path(@contest), notice: "Banner updated." }
        end
      else
        message = file.blank? ? "Choose an image to upload." : "Use a PNG, JPG, or WebP under 8 MB."
        redirect_to edit_contest_path(@contest), alert: message, status: :see_other
      end
    end
  end

  # No `prepare_onchain_contest` action (retired: retire-nonce-contest-prepare).
  # It built an admin-signed, creator-co-signed create anchored on the production
  # durable nonce, and nothing in the app called it: a nonce-anchored wire stays
  # landable until the nonce advances, so a hand-made POST could mint a create
  # that moved the creator's prize pool at any later time. Contest creates are
  # built by #create / #rebuild_create_tx / #generate_bundle, all Phantom-first
  # on a fresh blockhash (admin_signs: false).

  # Confirm an onchain contest after the creator has co-signed and submitted the tx.
  def confirm_onchain_contest
    rescue_and_log(target: @contest) do
      raise "Already onchain" if @contest.onchain?

      # OPSEC-010: server-derive the contest PDA from the (already-known)
      # contest slug; refuse to trust params[:contest_pda] without checking.
      derived_pda_b58 = Solana::Keypair.encode_base58(Solana::Vault.new.contest_pda(@contest.slug).first)
      raise "Contest PDA mismatch" unless params[:contest_pda] == derived_pda_b58

      verify_solana_transaction!(
        params[:tx_signature],
        instruction: "create_contest",
        signer: current_user.web3_solana_address,
        writable: derived_pda_b58
      )

      @contest.update!(
        onchain_contest_id: derived_pda_b58,
        onchain_tx_signature: params[:tx_signature],
        # A create built from onchain_params funds the USDT fee
        # (entry_fee_by_currency slot 1) on-chain.
        accepts_usdt: true
      )

      # BOTH keys, not just USDC: see #invalidate_wallet_balance_cache. The
      # create tx funds the prize pool from the creator's USDC ATA, so dropping
      # USDC alone leaves the warm USDT twin rendered as the whole wallet total.
      # (`accepts_usdt` above is a PRICE flag for future entrants — this
      # transaction moves no USDT.)
      invalidate_wallet_balance_cache if logged_in?

      render json: { success: true, tx: params[:tx_signature], pda: derived_pda_b58 }
    end
  rescue StandardError => e
    render json: { success: false, error: e.message }, status: :unprocessable_entity
  end

  # Audit H2 (2026-05-23): `payout_entry` was removed.
  #
  # It was a per-entry admin button that called `vault.transfer_spl` from
  # admin's USDC ATA → user's ATA. Combined with `Contest#grade!` ->
  # `settle_onchain!` (which already transfers prize-pool USDC to winners via
  # the 2-of-3 settle_contest cosign flow), the two paths together produced a
  # **double payout**: settle pays the winner on-chain, then admin pays again.
  #
  # The single source of truth for payouts is now on-chain settle. After
  # cosign confirms, winners receive USDC in their own ATA. No admin per-entry
  # button.

  # /contests/:id is a ROUTER, not a page. Once a single game on the slate has
  # started it sends the visitor to the live board; until then it renders the
  # contest page. The contest page keeps a URL of its own (#contest, below) so
  # the live board's "← Contest" button has somewhere to land that does not
  # bounce straight back.
  #
  # Only a BARE visit is routed. A URL carrying a query (?edit_entry=,
  # ?add_entry=, ?picks=) is asking for something the contest page does, so it
  # stays here.
  def show
    # A notice set by whatever redirected them here survives the extra hop: this
    # request never reads the flash, so Rails does not sweep it
    # (test/controllers/contest_router_test.rb pins that).
    return redirect_to live_contest_path(@contest) if route_to_live? && request.query_parameters.empty?

    load_contest_page
  end

  # The contest page itself, in every contest state — never routed.
  def contest
    load_contest_page
    render :show
  end

  # Admin view of the contest show page — bypasses the "hide picks while
  # open" guard so operators can see every entry's selections for moderation.
  # Same render path as #show; @admin_view is the helper hook.
  def admin
    @admin_view = true
    load_contest_page
    render :show
  end

  def leaderboard_poll
    version = params[:version].to_i
    current_version = @contest.updated_at.to_i

    if version == current_version
      render json: { changed: false }
    else
      load_contest_board_data
      partial = @contest.retired_format? ? "contests/final_standings" : "contests/turf_totals_leaderboard"
      html = render_to_string(partial: partial, locals: { compact: true, viewer: current_user })
      render json: { changed: true, version: current_version, html: html }
    end
  end

  # Live "active contest" page — real-time leaderboard + chat + games, pushed
  # over ActionCable (Contest::LiveBroadcast). Dedicated route for now; we'll
  # fold it into #show's live state later. Turf Totals only; a retired-format contest
  # redirects to the show page because it has no turf-totals board to draw.
  #
  # "not-yet-live redirects" used to be part of that sentence and is no longer
  # true — see below.
  # The live board, reachable in EVERY contest state.
  #
  # It used to redirect unless `@contest.live?` — that is `locked? && !settled?`,
  # a window that excludes both halves an operator actually wants: before the
  # lock (watching an empty board fill as the games start) and after the settle
  # (reading the final result). During the first watched QA rehearsal the page
  # built for watching redirected for the ENTIRE watchable run, because the
  # contest was still open while its fixtures played.
  #
  # The NAV BUTTON stays conditional — there is no reason to point at a live
  # board for a contest with nothing happening — but the URL always resolves.
  # A link an operator has is a link that should work.
  def live
    return redirect_to contest_path(@contest) unless @contest.turf_totals?

    load_contest_board_data
    @games = @contest.games_by_phase
    @focus_slug = default_focus_game_slug(@games)
  end

  def enter
    # Cancelled contests are terminal — no new entries (the on-chain program
    # rejects enter_contest on a Cancelled Contest PDA; mirror it here so the
    # UI fails fast with a clear message).
    if @contest.cancelled?
      return render json: { success: false, error: "This contest was cancelled." },
                    status: :unprocessable_entity
    end

    return if render_age_gate_required

    # Web3-only onboarding (AppFlags.web3_only_onboarding?) — the AUTHORITATIVE
    # half of the client's 'wallet_setup_required' blocker. An account with no
    # wallet at all cannot be entered on-chain in ANY contest, free included,
    # so refuse here rather than fail deeper with an opaque Solana error. The
    # wallet_setup flag tells the client to reopen the setup modal.
    if current_user.wallet_kind == :none
      return render json: {
        success: false,
        error: "Connect a Solana wallet to enter — entries are signed on-chain.",
        wallet_setup: true
      }, status: :unprocessable_entity
    end

    # Self-custody guard (task #11 Stage 3). Runs FIRST so it catches
    # self-custodied users regardless of cart / contest state. The server
    # must not auto-sign for them; route to the Phantom-prepare path.
    # Clients catch this 422 + the self_custodied flag and walk the user
    # through Phantom sign-in if they aren't already in an onchain_session.
    if current_user.self_custodied?
      return render json: {
        success: false,
        error: "Your wallet is self-custodied. Sign in with Phantom (or your imported wallet) and re-enter — Turf Monster will not auto-sign for you.",
        self_custodied: true
      }, status: :unprocessable_entity
    end

    # A payment already in the air is asked about first (either wallet, any
    # cart): landed means this hold is answered by that entry, gone means the
    # way is clear, unknown means 409 and the page polls.
    return if render_payment_in_flight(confirmed_as_success: true)

    # The cart entry is created by toggle_selection.
    entry = @contest.entries.cart.find_by(user: current_user)
    return render_no_cart_to_enter unless entry

    # Attribute any RPC writes spawned by this action to the cart entry —
    # OutboundRequestLogger falls back to Current.outbound_source so future
    # audit-table hunts (cf. project_0xbc4_send_burst_2026_05_26) can trace
    # sendTransaction rows back to the specific entry instead of source:nil.
    Current.outbound_source = entry

    # #enter is the WEB2 / managed server-signing path — it funds the entry with
    # the custodial keypair. A web3 session does not belong here at all: it enters
    # through prepare_entry -> confirm_onchain_entry, where the on-chain tx the
    # wallet signs IS the ownership proof (the per-entry SIWS signMessage was
    # removed 2026-05-24 for exactly that reason).
    #
    # This REPLACES a signature-verification branch that no client could reach.
    # Both boards POST here with headers only and no body, so its
    # `params[:signature].present?` was never true. It was not merely dead — it
    # was a fail-CLOSED gate, so deleting it outright would have let a web3
    # session walk into the server-signing path with no check at all. It used to
    # still fail, but only incidentally: a phantom-only account has no
    # web2_solana_address, so Entries::ManagedEntry#fund! raised "Managed wallet
    # missing keypair" — an accident of another guard rather than a decision.
    # THAT ACCIDENT IS NOW A DECISION, and it is the guard directly below this
    # one; a player reached it before anyone converted it (QA, 2026-09-07).
    #
    # So: refuse explicitly, and name the path the caller should be on. Same
    # shape as the self_custodied? guard above, which already routes rather than
    # merely refusing. The dead branch also consumed the SESSION NONCE if it ever
    # had fired (delete-before-verify), which would have broken a concurrent
    # login in another tab — one more reason not to leave it lying there.
    if onchain_session?
      return render json: {
        success: false,
        error: "Wallet sessions enter on-chain — use prepare_entry to build and sign the entry transaction.",
        self_custodied: true
      }, status: :unprocessable_entity
    end

    # THE OTHER HALF OF THAT SAME QUESTION, and the half a real player can
    # hit. The guard above turns away a session
    # that CAN sign. This one turns away a session that CANNOT — a self-custody
    # account whose current session was established by a WEB2 credential.
    #
    # Every earlier gate misses it, and each for its own honest reason:
    # `onchain_session?` is false (they signed in with Google, not a wallet);
    # `self_custodied?` is false (that column marks a deliberate EXPORT, not the
    # mere holding of a wallet); and `wallet_kind` is :phantom, not :none, so the
    # no-wallet refusal has nothing to say. So the request fell all the way
    # through to Entries::ManagedEntry#fund!, which raised "Managed wallet
    # missing keypair (cannot sign entry)" — the accident the comment above
    # already named, now arriving as a red card on a player's screen with the
    # step-up card sitting underneath it saying the right thing.
    #
    # WHY IT ASKS Web3StepUpPolicy INSTEAD OF RE-DERIVING THE POPULATION. That
    # policy is the one place that answers "does THIS SESSION owe a wallet
    # signature", and the auth paths already act on its answer. A second copy of
    # that rule here is how the entry path and the auth path end up disagreeing
    # about the same account — the card telling a player to sign while the entry
    # lets them through, or the reverse.
    #
    # AND WHY IT IS NOT THE POLICY ALONE. The policy's verdict is ADVISORY by
    # construction: a COMBO account (managed + linked wallet) owes a step-up and
    # can still enter, because Entries::ManagedEntry#fund! deliberately signs
    # and spends from the custodial address for exactly that account. What makes
    # the refusal a REFUSAL here is the second clause — there is no keypair to
    # sign with — which is the precondition of the raise, stated as a decision.
    # The fee clauses keep it to entries that are actually signed: a free
    # contest reaches no keypair at all, and walling one off would strand every
    # wallet-only player behind a signature nothing was going to ask for.
    #
    # ROUTE, DON'T MERELY REFUSE — the standard both guards above already set.
    # The blocker gives the board a reason to dispatch on (it opens the card in
    # place), and arm_web3_step_up_for — the same arming the Google collision
    # uses at the front door — makes the NEXT render open it too, for a player
    # who reloads rather than reads a modal.
    #
    # THE CONDITION LIVES IN #entry_step_up_refusal, not here, because #enter is
    # not the first gate this player meets: the hold-to-confirm button asks
    # #check_funding first and aborts on its verdict, so the two have to agree
    # about this account or the refusal below is unreachable — which is exactly
    # how it was (/tasks/funds-gate-ignores-web3-wallet).
    if (step_up = entry_step_up_refusal)
      arm_web3_step_up_for(current_user)
      return render json: {
        success: false,
        error: "Sign in with your wallet to enter — this account's entries are signed by the wallet itself.",
        blocker: { reason: "web3_step_up_required", mode: "web3", data: step_up.to_h }
      }, status: :unprocessable_entity
    end

    # Gate, fund and activate through Entries::ManagedEntry — the one path the
    # agent API's entry endpoint (Entries::ApiSubmission) also takes. It runs
    # every read-only gate under the contest row lock BEFORE the irreversible
    # on-chain consume/transfer, durably captures the signature outside the
    # lock, then confirms; a confirm! failure after a spend is swallowed there
    # and handed to Entries::OnchainReconcileJob (incident 2026-06-08).
    #
    # Funding priority is the web's: entry token
    # first, then USDC behind ENABLE_WEB2_USDC_ENTRY, else refuse. web3
    # (Phantom) sessions never reach here — they were turned away above and
    # fund via prepare_entry / confirm_onchain_entry.
    managed = Entries::ManagedEntry.new(contest: @contest, user: current_user,
                                        usdc_allowed: AppFlags.web2_usdc_entry?)

    rescue_and_log(target: entry, parent: @contest) do
      managed.call(entry)

      # Announce the join in chat once — only when the entry actually went
      # active. A post-broadcast confirm failure (reconcile pending) skips this;
      # the reconciler announces when it heals the entry.
      announce_contest_join(entry) if entry.active?

      respond_to do |format|
        format.html { redirect_to contest_path(@contest), notice: "#{current_user.display_name} entered the contest!" }
        format.json {
          seeds = post_entry_seeds_payload(entry,
                                          path: "managed",
                                          tx_signature: entry.onchain_tx_signature,
                                          token_consumed: managed.token_consumed?)
          render json: {
            success: true,
            # Present when this hold found an earlier payment's ticket and charged nothing.
            **(managed.first_payment_found? ? { message: Entries::PaymentCopy.message(:first_payment_landed) } : {}),
            redirect: contest_path(@contest),
            tx_signature: entry.onchain_tx_signature,
            # Flag for the client: true iff this entry was paid for by
            # an on-chain EntryTokenAccount consumption. Drives the
            # navbar 🎟️ punch animation (animateFreeEntryBadge).
            token_consumed: managed.token_consumed?,
            **seeds
          }
        }
      end
    end
  rescue Entries::ManagedEntry::PendingConfirmation => e
    render_entry_payment_pending(e.entry, status: :accepted) # sent; Entries::PaymentSettleJob finishes it
  rescue Entry::Payment::PinHeld => e
    render json: { success: false, **Entries::PaymentCopy.payload(e.code) }, status: :conflict
  rescue Entry::Payment::InFlight => e
    render_entry_payment_pending(e.entry, status: :conflict)
  rescue StandardError => e
    render_entry_error(e, payment_code: managed&.failure_code)
  end

  # Lightweight funding pre-check for the 2-second "Hold to Confirm" window
  # (2026-06-13). The client fires this the INSTANT the hold STARTS (without
  # awaiting) and acts on the resolved result when the hold COMPLETES (~2s
  # later): not-fundable → show the Top Up Wallet + abort the entry; fundable →
  # proceed with the existing confirm/entry. It does a FRESH, authoritative
  # balance read and NEVER touches the chain / enters.
  #
  # Why it exists: a fresh web2 (managed) wallet has no USDC ATA yet, so its
  # balance reads `null` client-side and slips past the hold-time
  # eligibilityBlocker (which fails OPEN on null) — so a $0 user would submit
  # and hit a doomed on-chain entry that fails with "custom program error: 0x1"
  # (SPL insufficient funds), a cryptic sim error instead of the Top Up Wallet.
  # This endpoint + the Entries::ManagedEntry#fund! safety net close that gap.
  #
  # JSON contract: { fundable: bool, reason: "no_funding"|null,
  #                  method: "token"|"usdc"|"usdt"|null }. Fail-CLOSED — any read
  # failure returns { fundable: false, reason: "no_funding" } so the worst case
  # the user ever sees is the Top Up Wallet, never the 0x1 sim error.
  #
  # ONE POPULATION IS DELIBERATELY NOT ANSWERED HERE, and it is not an exception
  # to fail-closed so much as a different question: an account whose only wallet
  # is self-custody, on a session that never proved it, owes a SIGNATURE rather
  # than money. See #entry_step_up_refusal at the top of the method body.
  def check_funding
    # Token presence + balances must be authoritative for THIS check, so drop
    # the 60s entry-tokens cache first — a just-consumed token must not read as
    # still-available (#entry_funding_status reads balances fresh off-chain).
    # CONSCIOUS COUPLING: this also cold-busts the shared
    # navbar token-badge cache, forcing an extra getProgramAccounts on the next
    # navbar read. Accepted for authoritative freshness — the buy-flow's own
    # polling (waits for the token to confirm before returning to the board)
    # largely closes the Helius post-mint index-lag window; the check_funding/ip
    # throttle caps the getProgramAccounts amplification.
    # NOT A MONEY QUESTION. An account whose ONLY wallet is self-custody, on a
    # session that never proved it, has no web2 address for #entry_funding_status
    # to price — so it returned [false, nil] WITHOUT EVER READING A BALANCE and
    # the board opened Get USDC at a player holding $31 on QA.
    # Answering `fundable` here is what makes #enter's step-up
    # refusal REACHABLE: confirmEntry only aborts the hold on a definitive
    # { fundable: false }, so proceeding hands the player to the one gate that
    # knows what to ask for. This does NOT price the web3 wallet — web2 entry
    # server-signs from web2_solana_address, and funding an entry off a wallet
    # the server cannot sign with would trade a false refusal for a doomed one.
    #
    # FIRST, so the population that owes a signature never pays for the
    # getProgramAccounts the cache bust below forces.
    return render json: { fundable: true, reason: nil, method: nil } if entry_step_up_refusal
    # NOR IS A CART THAT MAY ALREADY BE PAID FOR. A payment unresolved in this
    # contest, or a cart that once sent one (its ticket may exist, and the
    # payment that created it spent the very funds this check would look for),
    # is #enter's to answer: it reads the pinned ticket before any funding
    # check. Saying "not fundable" here would put the funds panel in front of
    # a player who has already paid.
    return render json: { fundable: true, reason: nil, method: nil } if payment_precedes_funding?

    current_user.bust_entry_tokens_cache!
    fundable, method = entry_funding_status
    render json: { fundable: fundable, reason: (fundable ? nil : "no_funding"), method: method }
  rescue StandardError => e
    # API path discipline: record to ErrorLog (capture_unlogged attaches the
    # @contest parent context, same as the stamp/recover endpoints), never raise
    # to the user, and fail CLOSED — the client hold then shows the Top Up Wallet.
    capture_unlogged(e, parent: @contest)
    render json: { fundable: false, reason: "no_funding", method: nil }
  end

  # Build an enter_contest transaction for Phantom users. Phantom signs first;
  # confirm_onchain_entry validates, admin-cosigns, broadcasts, and verifies.
  def prepare_entry
    if @contest.cancelled?
      return render json: { success: false, error: "This contest was cancelled." },
                    status: :unprocessable_entity
    end

    return if render_age_gate_required

    entry = @contest.entries.cart.find_by(user: current_user)
    return render json: { error: "No cart entry found" }, status: :unprocessable_entity unless entry

    Current.outbound_source = entry  # audit-log attribution; see #enter

    # Single-signature entry flow (2026-05-24): the per-entry SIWS
    # signMessage check was removed because the on-chain TX signed in
    # confirm_onchain_entry below is itself the wallet-ownership proof —
    # Anchor rejects any enter_contest whose signer doesn't match
    # the entry PDA's owner. We still require that this Rails session
    # was established via a Phantom signature at login (onchain_session?)
    # so a stolen email/password cookie can't pivot into the on-chain
    # entry flow.
    return render json: { success: false, error: "Phantom session required" }, status: :forbidden unless onchain_session?

    # A BROADCAST STILL AWAITING ITS VERDICT BLOCKS A SECOND WIRE. A submitted,
    # signed row for any of this player's entries on this contest may already
    # have moved the money; building another
    # transaction here is how one entry gets paid for twice. The player waits for
    # recover_pending_entry instead, which the client calls with this slug.
    if (in_flight = player_broadcast_awaiting_verdict(@contest))
      return render_entry_still_confirming(in_flight, status: :conflict)
    end
    # The other wallet's payment, another cart's, or THIS cart's own ticket:
    # the pinned ticket is read before a wire is built, and a cart whose ticket
    # exists is confirmed from it instead of being handed a wire that can only
    # fail ("already in use").
    return if render_payment_in_flight(drafts: :pinned)

    # Currency selection (2026-06-10): "usdc" (default, currency_idx 0) or
    # "usdt" (currency_idx 1). Strict allow-list — anything else is a client
    # bug. USDT only works on contests whose on-chain entry_fee_by_currency
    # funded slot 1 at creation (accepts_usdt) — older contests have an
    # immutable zero there and the program would reject with EntryFeeNotSet
    # (6027), so refuse up front with a clear error instead.
    currency = (params[:currency].presence || "usdc").to_s.downcase
    unless %w[usdc usdt].include?(currency)
      return render json: { success: false, error: "Unsupported currency #{params[:currency].to_s.inspect} — use \"usdc\" or \"usdt\"." },
                    status: :unprocessable_entity
    end
    if currency == "usdt" && !@contest.accepts_usdt?
      return render json: { success: false, error: "This contest doesn't accept USDT — enter with USDC instead." },
                    status: :unprocessable_entity
    end
    currency_idx = currency == "usdt" ? 1 : 0
    entry_mint   = currency_idx == 1 ? Solana::Config::USDT_MINT : Solana::Config::USDC_MINT

    rescue_and_log(target: entry, parent: @contest) do
      raise "Contest is not onchain" unless @contest.onchain_verified?
      raise "Phantom wallet required" unless current_user.phantom_wallet?

      active_count = @contest.entries.where(status: [:active, :complete]).count
      raise "Contest is full" if @contest.max_entries && active_count >= @contest.max_entries

      entry.assert_selections_pickable! # validate selections: a legacy cart's later-week row is refused HERE, before the wallet prompt
      raise "Exactly #{@contest.picks_required} selections required" unless entry.selections.count == @contest.picks_required
      entry.selections.includes(slate_matchup: :game).each do |s|
        raise "#{s.slate_matchup.team.name}'s game has already started" if s.slate_matchup.pick_locked?
      end

      vault = Solana::Vault.new
      ensure_onchain_season_ready!(@contest.season_id, vault: vault)

      # Pin the entry's slot: probed for a free index ONCE (a contest Reset
      # leaves orphaned tickets behind), then reused by every retry, so a second
      # wire can only ever name the ticket the first one pays for.
      # See Entry::Payment#pin_payment_slot!.
      entry.pin_payment_slot!(current_user.web3_solana_address, vault)

      # Ensure user's onchain account exists and is current (auto-migrate if needed).
      # v0.16: username is required at PDA creation (validate_username on chain
      # enforces >= 3 chars). Pass current_user.username through.
      #
      # Its own budget, not just the request's: it is a read plus, for a new
      # player, a create-and-confirm, all before the wallet prompt can open.
      Solana::Client.with_wait_budget(SolanaWaitBudget::ENSURE_USER_ACCOUNT) do
        vault.ensure_user_account(current_user.web3_solana_address, username: current_user.username)
      end

      # FUNDING PRIORITY — entry token first, then the currency transfer. Same
      # order the web2 path has used since the unified-funding spec (see
      # Entries::ManagedEntry#fund!); until this task the Phantom path skipped
      # straight to the transfer, so a Phantom wallet holding a token was charged
      # USDC anyway and the token sat unspent.
      #
      # Scoped to the SIGNER address, not #solana_address, for the reason the web2
      # path scopes to its own: the wallet that signs the consume must OWN the
      # token or the program refuses it (owner != signer). Here they coincide —
      # Phantom signs and #web3_solana_address is what it signs as — and saying so
      # explicitly keeps that from becoming a silent coincidence.
      entry_token = current_user.next_unconsumed_entry_token_for(current_user.web3_solana_address)

      result =
        if entry_token
          # The token IS the payment: no SPL transfer, so no ATA is needed and
          # currency_idx carries no meaning on this wire.
          vault.build_enter_contest_with_token(
            current_user.web3_solana_address,
            @contest.slug,
            entry.entry_number,
            entry_token[:pda],
            season_id: @contest.season_id
          )
        else
          # v0.16: the user's ATA for the SELECTED currency must exist before they
          # can transfer from it. init_if_needed isn't used in the instruction so
          # we create it here (USDC for currency_idx 0, USDT for 1).
          vault.ensure_ata(current_user.web3_solana_address, mint: entry_mint)

          # v0.16 collapsed `enter_contest` + `enter_contest_direct` into a
          # single unified `enter_contest` instruction. currency_idx selects the
          # vault's accepted_currencies slot (0 = USDC, 1 = USDT) — validated
          # against @contest.accepts_usdt above.
          vault.build_enter_contest(
            current_user.web3_solana_address,
            @contest.slug,
            entry.entry_number,
            currency_idx: currency_idx,
            season_id: @contest.season_id
          )
        end

      # Persist a PendingTransaction so a refresh mid-flight (between Phantom's
      # sign and confirm_onchain_entry) leaves a server-side trail. In the
      # Phantom-FIRST flow (2026-06-05) broadcast is server-side, so the
      # signature + `confirmed` status are stamped in confirm_onchain_entry; this
      # row starts `pending` with no signature (nothing is broadcast until the
      # client returns Phantom's signed bytes to confirm_onchain_entry).
      ptx = PendingTransaction.create!(
        tx_type: "enter_contest",
        serialized_tx: result[:serialized_tx],
        status: "pending",
        target: entry,
        initiator_address: current_user.web3_solana_address,
        # entry_token_pda is the SERVER's record of what it prepared: the cosign
        # guard and the broadcast verification both read it back rather than
        # trusting the wire, so a client cannot present a token consume against
        # an entry we priced in USDC (or the reverse).
        metadata: { entry_pda: result[:entry_pda], contest_slug: @contest.slug, currency_idx: currency_idx,
                    funding: (entry_token ? "token" : "transfer"),
                    entry_token_pda: entry_token && entry_token[:pda],
                    # THE DEADLINE, RECORDED WITH THE WIRE IT BELONGS TO. Past
                    # this block height the transaction can never land, so
                    # confirm_onchain_entry can tell "the player took too long"
                    # from "the program refused" WITHOUT broadcasting to find
                    # out. Stored rather than re-derived because the blockhash
                    # this wire is anchored on is only knowable here.
                    last_valid_block_height: result[:last_valid_block_height] }.to_json
      )

      render json: {
        success: true,
        serialized_tx: result[:serialized_tx],
        entry_id: entry.id,
        entry_pda: result[:entry_pda],
        ptx_slug: ptx.slug,
        # Advisory for the client's copy only — the server decides the funding and
        # re-reads its own decision at confirm time.
        token_funded: entry_token.present?,
        # SAME CONTRACT, FOR THE SAME REASON: the sign card names a currency, and
        # the server is the only party that knows which one it priced. It applied
        # the "usdc" default above, so a board that offers no picker sends no
        # currency and cannot name one, and its sign card would render "Approve
        # the  transfer in your wallet..." with the token missing and a double
        # space. Echoing the decision means a call site can
        # never disagree with the transfer it is about to ask for.
        currency: currency
      }
    end
  rescue Entry::Payment::PinHeld => e
    render json: { success: false, **Entries::PaymentCopy.payload(e.code) }, status: :conflict
  rescue Entry::Payment::InFlight => e
    render_entry_payment_pending(e.entry, status: :conflict)
  rescue StandardError => e
    render_entry_error(e)
  end

  # Retire an entry transaction that never received the user's wallet
  # signature. Phantom can dismiss or invalidate a pending request while the
  # page remains open; expiring that unsigned server record lets the client
  # prepare a fresh blockhash and retry in place. A row with a signature is
  # deliberately immutable here because it may already have been broadcast
  # and must go through recover_pending_entry instead.
  def discard_prepared_entry
    return render json: { error: "Missing ptx_slug" }, status: :unprocessable_entity if params[:ptx_slug].blank?

    ptx = PendingTransaction.find_by(slug: params[:ptx_slug], tx_type: "enter_contest", target_type: "Entry")
    return render json: { error: "Pending transaction not found" }, status: :not_found unless ptx

    entry = ptx.target
    authorized = current_user&.web3_solana_address.present? &&
      ptx.initiator_address.present? &&
      entry.is_a?(Entry) &&
      entry.contest_id == @contest.id &&
      entry.user_id == current_user&.id &&
      ptx.initiator_address == current_user&.web3_solana_address
    return render json: { error: "Not authorized" }, status: :forbidden unless authorized

    # The guard belongs in the WHERE, not in Ruby. Reading tx_signature here and
    # writing on the next line leaves a window: the signature broadcast can land
    # and stamp the row in between, and this would then expire a transaction that
    # actually SUCCEEDED — stranding a paid-for entry with no way back. Letting
    # the database re-check the same condition it is updating under closes it,
    # and the affected-row count IS the verdict: 1 means this request retired it,
    # 0 means someone else got there first, which is not an error.
    #
    # update_all skips validations and Sluggable's before_save by design — the
    # row already has its slug, and "expired" is a member of the status
    # inclusion list this bypasses.
    retired = PendingTransaction
      .where(id: ptx.id, status: %w[pending submitted], tx_signature: [nil, ""])
      .update_all(status: "expired", updated_at: Time.current) == 1

    render json: { retired: retired }
  rescue StandardError => e
    capture_unlogged(e, parent: @contest)
    render json: { retired: false, error: e.message }, status: :unprocessable_entity
  end

  # Resolve a PendingTransaction stranded by a mid-flight refresh. The
  # client polls this when the contest page loads with a pending/submitted
  # PT belonging to the current user. Three outcomes:
  #   - confirmed:  signature finalized on-chain → entry promoted to active,
  #                 PT marked confirmed, client redirects to the contest show page
  #   - processing: still propagating, or the chain read errored (a 429, a
  #                 lagging node) → PT stays submitted, client re-polls
  #   - failed:     on-chain err, never broadcast, provably dead (wall clock AND
  #                 block height past the deadline), or a definitive verify
  #                 refusal → PT failed, the user is free to retry
  def recover_pending_entry
    return render json: { error: "Missing ptx_slug" }, status: :unprocessable_entity if params[:ptx_slug].blank?
    ptx = PendingTransaction.where(status: %w[pending submitted]).find_by(slug: params[:ptx_slug])
    return render json: { status: "missing" } unless ptx
    return render json: { error: "Not authorized" }, status: :forbidden unless ptx.initiator_address == current_user&.web3_solana_address

    entry = ptx.target
    return render json: { error: "Invalid PT target" }, status: :unprocessable_entity unless entry.is_a?(Entry) && entry.contest_id == @contest.id
    # Defense-in-depth (Lazarus audit #1): the target entry must belong to the
    # caller. Today this is implied by the initiator_address check above plus
    # the fact that prepare_entry is the only enter_contest PT creator, but
    # asserting entry ownership explicitly keeps that invariant from becoming
    # silently load-bearing if another PT-creation path is ever added.
    return render json: { error: "Not authorized" }, status: :forbidden unless entry.user_id == current_user&.id
    prepared_token_pda = prepared_entry_token_pda(ptx)

    # Already-active entry → close the loop on the PT and short-circuit. The
    # activation can commit before the live path reaches its token-cache bust;
    # recovery therefore owes that invalidation too when the server record says
    # this attempt consumed a token. The bust is idempotent.
    if entry.active?
      ptx.update!(status: "confirmed")
      current_user.bust_entry_tokens_cache! if prepared_token_pda
      return render json: {
        status: "confirmed",
        redirect: contest_path(@contest),
        tx_signature: entry.onchain_tx_signature
      }
    end

    # No server-stamped signature scenario. In the Phantom-FIRST flow broadcast
    # is server-side INSIDE confirm_onchain_entry, and the signature is stamped
    # by `before_send:` BEFORE the bytes are sent — not after, as it was until
    # turf-adopts-cosign-primitives (A1). That makes this branch's premise
    # STRONGER, not weaker: a blank tx_signature means the send was never even
    # REACHED, so nothing can have landed, and it is SAFE to release the user to
    # retry (the entry keeps its pinned slot, Entry::Payment#pin_payment_slot!).
    # A broadcast that was attempted and then failed
    # ANYWHERE leaves a STAMPED PT (status "submitted", signature present), which
    # skips this branch and falls through to the one verdict below.
    if ptx.tx_signature.blank?
      fail_recovered_entry_ptx(ptx)
      return render json: { status: "failed", error: "Your last entry did not go through — try again." }
    end

    # ONE VERDICT (Entries::PaymentSettlement), the same one the managed rail,
    # the sweep and #entry_payment_status use. It reads the finalized height,
    # then the signature's status, then the ticket, and releases the row only
    # under Entry::Payment#payment_release_allowed?: a read that errors, a
    # node that lags, or a wire inside its window all answer `processing`, and
    # the 409 stands (recovery-never-fails-landed-entries). The client owns the
    # polling cadence. A landed wire is verified as this wallet's entry
    # instruction on the server-derived ticket before it is credited
    # (OPSEC-010 / Lazarus audit #1).
    adopt_stamped_wire(entry, ptx)
    settled = Entries::PaymentSettlement.call(entry)

    if settled.confirmed?
      # The consume flipped the token on-chain; the cache bust is idempotent.
      current_user.bust_entry_tokens_cache! if prepared_token_pda
      render json: { status: "confirmed", redirect: contest_path(@contest), tx_signature: entry.reload.onchain_tx_signature }
    elsif settled.released?
      render json: { status: "failed", error: Entries::PaymentCopy.message(settled.code) }
    elsif settled.landed?
      render json: { status: "held", error: Entries::PaymentCopy.message(:landed) } # paid, and a gate refused it: the row and the 409 stay
    else
      render json: { status: "processing" }
    end
  rescue StandardError => e
    capture_unlogged(e, parent: @contest)
    render json: { status: "error", error: e.message }, status: :unprocessable_entity
  end

  # Confirm an onchain entry. Phantom-FIRST flow (2026-06-05): the client now
  # sends the Phantom-SIGNED-but-not-broadcast wire bytes (`signed_tx`, base64,
  # requireAllSignatures:false). The SERVER cosigns with the admin keypair
  # (Transaction.cosign_wire), runs a simulateTransaction pre-flight, broadcasts,
  # waits for confirmation, THEN runs the existing on-chain verification.
  #
  # Why the order flipped: when the server pre-signs and Phantom signs second,
  # Phantom's Lighthouse heuristics flag the multi-signer ordering ("could be
  # malicious"). Phantom signing the fully-unsigned tx first clears that rule.
  # Broadcast moving server-side means the server now owns + stamps the tx
  # signature; the browser-broadcast stamp endpoint is retired.
  def confirm_onchain_entry
    if @contest.cancelled?
      return render json: { success: false, error: "This contest was cancelled." },
                    status: :unprocessable_entity
    end

    entry = @contest.entries.find_by(id: params[:entry_id], user: current_user, status: :cart)
    return render json: { error: "Entry not found" }, status: :not_found unless entry

    Current.outbound_source = entry  # audit-log attribution; see #enter

    ptx = nil # assigned in the block; the rescue below reads it to tell sent from unsent
    rescue_and_log(target: entry, parent: @contest) do
      raise "Wallet not linked" unless current_user.web3_solana_address.present?
      raise "Missing signed transaction" if params[:signed_tx].blank?

      # PRE-FLIGHT (backend discipline #2): run the read-only eligibility gates
      # BEFORE the irreversible cosign+broadcast below. The broadcast is
      # server-side here (cosign_and_broadcast_entry), so a gate failure must
      # raise NOW — nothing signed, nothing broadcast, entry stays `cart`. The
      # post-broadcast Entry#confirm_onchain! re-runs the SAME assert_enterable!
      # as its backstop (no drift); without this pre-flight a stale lock-time /
      # filled-contest / duplicate-combo between #prepare_entry and here would
      # only surface AFTER the on-chain payment moved (the 2026-06-08 ordering
      # bug, in the Phantom path).
      entry.assert_enterable!; preflight_at = Time.current # the post-broadcast backstop judges its time gates as of THIS pass

      vault = Solana::Vault.new

      # What did the SERVER prepare — a token consume or a currency transfer?
      # Read it off the PendingTransaction #prepare_entry wrote, before anything
      # is cosigned. The lookup is hoisted above the cosign (it used to sit after
      # the broadcast, purely to stamp the signature) because the answer now gates
      # the cosign itself — and because the row is what the expectation is built
      # FROM, and what `before_send` stamps before the broadcast rather than
      # after it.
      ptx = PendingTransaction.where(target: entry, status: %w[pending submitted],
                                     initiator_address: current_user.web3_solana_address)
                              .order(:created_at).last
      prepared_token_pda = prepared_entry_token_pda(ptx)

      # Audit C1 (admin blind-cosign): state what the SERVER BUILT, from the wire
      # the server STORED, before the admin signs anything. The expectation is
      # rebuilt from ptx.serialized_tx — written pre-broadcast by #prepare_entry —
      # never from params, because a wire from the client is the thing being
      # judged, not a source of truth about it. It also re-asserts that the
      # stored wire names THIS session's wallet as its cosigner.
      #
      # Solana::Cosign::Expectation then judges the returned wire by MEANING:
      # admin in account 0 and writable, the signer set exactly admin + this
      # wallet, and — once ComputeBudget and Phantom's Lighthouse assertions are
      # set aside — the built instruction EXACTLY, same accounts in the same
      # order, same data. A crafted SystemProgram.transfer{from: admin},
      # mint_entry_token or grant_seeds cannot survive that comparison.
      expectation = vault.cosign_expectation(
        ptx&.serialized_tx,
        wallet_address: current_user.web3_solana_address,
        last_valid_block_height: prepared_last_valid_block_height(ptx)
      )

      # Server-side: admin cosign (fills the empty admin slot in the
      # Phantom-signed wire tx) → deadline check → simulateTransaction pre-flight
      # → stamp → broadcast → confirm.
      #
      # THE STAMP IS NOW A PRECONDITION OF THE BROADCAST, NOT THE LINE AFTER IT.
      # `before_send` runs after every check that can refuse the wire and BEFORE
      # the bytes leave, with the signature the cosigned wire already carries. It
      # closes the window this flow used to have: the stamp sat twelve lines
      # below the broadcast, so a crash, a dyno restart or a failed `update!` in
      # between left a row reading "never broadcast" for money that had already
      # moved — and `recover_pending_entry` would then let the player pay twice.
      #
      # A1 (double-charge guard) is unchanged in intent and stronger in fact: the
      # row still carries the signature before anything downstream can raise, and
      # now it cannot be broadcast without it. If this `update!` raises, nothing
      # is sent.
      tx_signature = vault.cosign_and_broadcast_entry(
        params[:signed_tx],
        expectation: expectation,
        # broadcast_at is the anchor recover_pending_entry's never-landed verdict
        # reads (OnchainSendVerdict); it must be written before the send, here.
        # The stamp is conditional (#stamp_entry_broadcast!): a second confirm
        # racing on this row loses here and sends nothing.
        before_send: ->(signature) { stamp_entry_broadcast!(ptx, signature) if ptx }
      )

      # OPSEC-010 / Lazarus audit #1: server-derive the entry PDA, cross-check
      # the client-supplied one, assert the broadcast TX is the v0.16
      # enter_contest IX signed by the user's wallet writing to that PDA, then
      # activate. Shared with the crash-recovery path so neither can drift.
      verify_and_confirm_onchain_entry!(entry, tx_signature,
                                        expected_entry_pda: params[:entry_pda],
                                        entry_token_pda: prepared_token_pda,
                                        vault: vault, as_of: preflight_at)

      ptx&.update!(status: "confirmed")

      # The on-chain EntryTokenAccount.consumed flag just flipped. Drop the 60s
      # entry-tokens cache — BOTH layers, which is what #bust_entry_tokens_cache!
      # now does — so the navbar badge, the next hold-to-confirm label and a
      # follow-up entry all read the spent token as spent. The web2 path gets this
      # from Vault#enter_contest_with_token, which the Phantom path never reaches
      # (the consume rides the client's broadcast, not ours).
      current_user.bust_entry_tokens_cache! if prepared_token_pda

      # Confirmed (Phantom path, token or currency) — announce the join in chat once.
      announce_contest_join(entry)

      seeds = post_entry_seeds_payload(entry,
                                      path: "phantom-direct",
                                      tx_signature: tx_signature,
                                      token_consumed: prepared_token_pda.present?)
      render json: {
        success: true,
        redirect: contest_path(@contest),
        tx_signature: tx_signature,
        # Same flag the managed path returns: drives the navbar token punch
        # (animateFreeEntryBadge) when the entry was paid for with a token.
        token_consumed: prepared_token_pda.present?,
        **seeds
      }
    end
  rescue Solana::Vault::UnsafeCosignError, Solana::Cosign::WireRejected => e
    # Audit C1: the submitted wire didn't match the entry we prepared, so the
    # admin never cosigned and nothing was broadcast. BOTH halves of that
    # boundary land here — UnsafeCosignError when this server could not state
    # what it built, WireRejected when the returned wire is not it.
    #
    # The reason is logged HERE and returned NOWHERE: WireRejected#reason is a
    # short stable code (:instruction_accounts_mismatch, :lighthouse_memory_write,
    # :signer_set_mismatch …) and its message carries detail that would tell an
    # attacker exactly which check tripped. The client gets only a generic
    # message and the stable `code` its retry UX keys off.
    Rails.logger.warn(
      "[cosign][rejected] entry_id=#{params[:entry_id]} wallet=#{current_user.web3_solana_address} " \
      "reason=#{e.respond_to?(:reason) ? e.reason : e.class.name}: #{e.message}"
    )
    render json: {
      success: false,
      code: "tx_rejected",
      error: "For your security we couldn't co-sign this transaction — it didn't match the entry we prepared. Please try again."
    }, status: :unprocessable_entity
  rescue StandardError => e
    # AFTER THE STAMP, A FAILURE IS NOT A REFUSAL. Once before_send has written the
    # signature the bytes may be on chain, so a 429 on the verify or a lost
    # confirmation poll is "sent, still confirming", never the interpreter's
    # "try again". Read from the database, not the in-memory row: a stamp whose
    # update! raised leaves its attributes set on the object and nothing sent.
    in_flight = ptx && PendingTransaction.where(id: ptx.id).merge(awaiting_verdict_scope).first
    if in_flight
      capture_unlogged(e, target: entry, parent: @contest)
      render_entry_still_confirming(in_flight, status: :accepted)
    else
      render_entry_error(e)
    end
  end

  def clear_picks
    # Asked BEFORE the cart is loaded: a lapsed attempt is released by it, and
    # a pinned cart whose ticket exists is confirmed, never cleared into a new slot.
    return if render_payment_in_flight(drafts: :pinned)

    entry = @contest.entries.cart.find_by(user: current_user)

    # A CART WHOSE PAYMENT IS STILL CONFIRMING IS NOT CLEARABLE. Abandoning it
    # releases its entry_number (Entry#release_slot_if_abandoned), and recovery
    # then cannot derive the entry PDA to verify the payment that landed — the
    # row failed, the 409 lifted, and a new cart paid a second time
    # (recovery-never-fails-landed-entries). The board resolves it through
    # recover_pending_entry instead, by this slug.
    if entry && current_user.web3_solana_address.present? &&
       (in_flight = awaiting_verdict_scope.where(target: entry).order(created_at: :desc).first)
      return respond_to do |format|
        format.html { redirect_to contest_path(@contest), alert: ENTRY_STILL_CONFIRMING_MESSAGE }
        format.json { render_entry_still_confirming(in_flight, status: :conflict) }
      end
    end

    rescue_and_log(target: entry, parent: @contest) do
      # Locked and re-read (Entry::Payment#abandon_draft_cart!): a payment that
      # began after the cart was loaded keeps it, and the player is told which.
      return render_cart_kept(entry) unless entry.nil? || entry.abandon_draft_cart!

      respond_to do |format|
        format.html { redirect_to contests_path, notice: "Picks cleared" }
        format.json { render json: { success: true } }
      end
    end
  rescue StandardError => e
    respond_to do |format|
      format.html { redirect_to contests_path, alert: e.message }
      format.json { render json: { success: false, error: e.message }, status: :unprocessable_entity }
    end
  end

  def toggle_selection
    unless @contest.open?
      return render json: { error: "Contest is not open" }, status: :unprocessable_entity
    end

    matchup = @contest.matchups.find_by(id: params[:matchup_id])
    return render json: { error: "Matchup not found" }, status: :not_found unless matchup

    # Picks are fixed while their payment is unresolved. Removing the last pick
    # destroys the cart, so a cart that ever sent a payment is asked first too.
    return if render_payment_in_flight(drafts: :attempted)

    entry = @contest.entries.find_or_create_by!(user: current_user, status: :cart)

    rescue_and_log(target: entry, parent: @contest) do
      selections_hash = entry.toggle_selection!(matchup)

      if selections_hash.nil?
        render json: { selections: {}, selection_count: 0 }
      else
        render json: { selections: selections_hash, selection_count: selections_hash.size }
      end
    end
  rescue Entry::Payment::InFlight => e
    render_entry_payment_pending(e.entry, status: :conflict)
  rescue StandardError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # The page's poll while a payment is unresolved: ask the chain, answer with
  # one of four words. `confirmed` (you're in), `retry` (it paid nothing; the
  # cart is a draft again and the sentence says why), `pending` (ask again),
  # `held` (paid, and the entry needs us).
  def entry_payment_status
    entry = @contest.entries.find_by(slug: params[:entry].to_s, user: current_user)
    return render json: { status: "retry", **Entries::PaymentCopy.payload(:failed) } unless entry

    Entries::PaymentSettlement.call(entry) if entry.payment_in_flight?
    entry.reload
    if entry.active? || entry.complete?
      render json: { status: "confirmed", redirect: contest_path(@contest), tx_signature: entry.onchain_tx_signature,
                     message: "You're in! Good luck." }
    elsif entry.payment_in_flight?
      copy = unresolved_payment_copy(entry)
      render json: { status: copy[:code] == "pending" ? "pending" : "held", **copy } # held: the card stops polling and says where to go
    else
      render json: { status: "retry", **Entries::PaymentCopy.payload(entry.payment_refusal_code.presence || :failed) }
    end
  rescue StandardError => e
    capture_unlogged(e, parent: @contest)
    render json: { status: "pending", **Entries::PaymentCopy.payload(:pending) }
  end

  def simulate_game
    rescue_and_log(target: @contest) do
      game = @contest.simulate_next_game!
      redirect_to @contest, notice: "Simulated #{game.home_team.name} vs #{game.away_team.name}: #{game.home_score}-#{game.away_score}"
    end
  rescue StandardError => e
    redirect_to @contest || contests_path, alert: e.message
  end

  def grade
    rescue_and_log(target: @contest) do
      @contest.grade!

      respond_to do |format|
        format.html { redirect_to @contest, notice: @contest.grade_notice }
        format.json {
          render json: {
            success: true,
            redirect: contest_path(@contest),
            tx_signature: @contest.onchain_tx_signature
          }
        }
      end
    end
  rescue StandardError => e
    respond_to do |format|
      format.html { redirect_to @contest || contests_path, alert: e.message }
      format.json { render json: { success: false, error: e.message }, status: :unprocessable_entity }
    end
  end

  def fill
    rescue_and_log(target: @contest) do
      @contest.fill!(users: User.where(email: [
        "alex@mcritchie.studio", "mason@mcritchie.studio",
        "mack@mcritchie.studio", User::TURF_HOUSE_EMAIL
      ]))
      redirect_to @contest, notice: "Contest filled with #{@contest.entries.where(status: [:active, :complete]).count} entries!"
    end
  rescue StandardError => e
    redirect_to @contest || contests_path, alert: e.message
  end

  # Set the contest lock time (derived-lock model, v0.17). `in_seconds` defaults
  # to 0 = "lock now"; a positive value schedules a near-future lock (e.g. the
  # "Lock in 30s" testing button, to watch the countdown engage). On-chain is
  # master: flip the chain first (when on-chain), then mirror to starts_at so the
  # derived `locked?` + the page countdown agree.
  def lock
    rescue_and_log(target: @contest) do
      # OFF-CHAIN CONTESTS ONLY. This action used to broadcast the lock with the
      # admin key before mirroring starts_at — one always-online key deciding a
      # deadline that is worth money in both directions (see #update for why the
      # program's 2-of-3 escalation does not cover extending a live window).
      # The on-chain lock now moves ONLY through the Phantom-signed pair
      # (#prepare_lock_time → #confirm_lock_time), which is what every Lock
      # button renders.
      #
      # An off-chain contest keeps this path in full: there is no chain row to
      # disagree with, so moving starts_at IS the whole lock. That is the only
      # contest the e2e live-page lane locks, and the reason this action stays.
      #
      # Refusing rather than skipping the broadcast, for the same reason as
      # #update: a DB-only lock on an on-chain contest reads "locked" on a page
      # whose program still accepts entries.
      if @contest.onchain_verified?
        raise "This contest's lock time lives on chain. Use the Phantom-signed " \
              "Lock button — the server key no longer signs a lock change."
      end

      seconds = params[:in_seconds].to_i.clamp(0, 3600)
      lock_at = Time.current + seconds.seconds
      @contest.update!(starts_at: lock_at)
      notice = seconds.positive? ? "Lock scheduled — entries close in #{seconds}s." : "Contest locked — entries closed."
      redirect_to @contest, notice: notice
    end
  rescue StandardError => e
    redirect_to @contest || contests_path, alert: e.message
  end

  # Phantom-prepared lock (web3). set_contest_lock_time is 1-of-3 and the admin's
  # Phantom is a vault signer, so a single Phantom signature authorizes it.
  # prepare_lock_time builds the TX (bot pays the fee, Phantom signs the admin
  # slot); the client signs and POSTs the signed wire to confirm_lock_time,
  # which verifies it is the transaction this server would build, bot-signs,
  # simulates, broadcasts over the server's credentialed RPC, confirms, verifies
  # what landed, and only then mirrors starts_at (chain is master — DB only
  # moves post-confirm). THE BROWSER NEVER BROADCASTS: on mainnet it could only
  # reach the free public RPC, which answered `403 Access forbidden`
  # (server-broadcasts-contest-lock, 2026-10-03; cosign.js fixed the same
  # defect on 2026-09-05). See #broadcast_contest_time!.
  #
  # TWO WAYS TO NAME THE MOMENT, because the quick buttons and a real reschedule
  # want different things and only one of them fits a relative offset:
  #
  #   in_seconds      RELATIVE, clamped 0..3600 — "Lock now" and the "Lock in
  #                   60s" testing buttons on the contest page.
  #   lock_timestamp  ABSOLUTE Unix seconds — the only shape that can say "next
  #                   Sunday at 4:25pm" for an NFL flex reschedule. `0` CLEARS
  #                   the lock and re-opens entries; that is the program's own
  #                   contract, not a convention invented here (turf_vault
  #                   set_contest_lock_time: "new_lock_timestamp == 0 clears
  #                   the lock (enterable indefinitely)").
  #
  # The absolute form wins when present. WITHOUT IT THIS ENDPOINT COULD NOT
  # REPLACE THE SERVER-SIGNED PATH IT RETIRES: the old #update sent an unclamped
  # absolute timestamp and sent 0 to clear, so a relative-only Phantom route
  # would have removed two operator capabilities rather than moving them onto
  # the operator's own key.
  def prepare_lock_time
    return render json: { success: false, error: "Phantom session required" }, status: :forbidden unless onchain_session?

    rescue_and_log(target: @contest) do
      raise "Contest is not onchain" unless @contest.onchain_verified?
      raise "Phantom wallet required" unless current_user.phantom_wallet?
      raise "Contest already concluded — lock time can't change" if @contest.graded?

      lock_ts = requested_lock_timestamp

      result = Solana::Vault.new.build_set_contest_lock_time(
        @contest.slug, lock_ts, admin_pubkey: current_user.web3_solana_address
      )

      render json: { success: true, serialized_tx: result[:serialized_tx], lock_timestamp: lock_ts }
    end
  rescue StandardError => e
    render json: { success: false, error: e.message }, status: :unprocessable_entity
  end

  def confirm_lock_time
    rescue_and_log(target: @contest) do
      raise "Wallet not linked" unless current_user.web3_solana_address.present?
      # ABSENT AND ZERO ARE DIFFERENT ANSWERS. Absent is a malformed call; zero
      # is the operator CLEARING the lock, which the program defines as valid
      # (`new_lock_timestamp == 0` = enterable indefinitely). `.to_i.positive?`
      # collapsed the two and made clearing unreachable through Phantom — the
      # one capability the retired server-signed #update still had, since it
      # sent `starts_at&.to_i || 0`.
      raise "Missing lock timestamp" unless params[:lock_timestamp].present?
      lock_ts = params[:lock_timestamp].to_i
      raise "Lock timestamp can't be negative" if lock_ts.negative?

      tx_signature = broadcast_contest_time!("set_contest_lock_time", lock_ts)

      # Chain is master — mirror starts_at only after the on-chain TX confirms.
      # nil is the DB's spelling of chain 0: the same mapping the server-signed
      # path used in reverse when it sent `starts_at&.to_i || 0`.
      @contest.update!(starts_at: lock_ts.zero? ? nil : Time.at(lock_ts))

      render json: { success: true, redirect: contest_path(@contest), locks_at: @contest.locks_at&.iso8601,
                     tx_signature: tx_signature }
    end
  rescue Solana::Vault::UnsafeCosignError, Solana::Cosign::WireRejected => e
    render_contest_time_rejection(e)
  rescue StandardError => e
    render json: { success: false, error: contest_time_failure_message(e) }, status: :unprocessable_entity
  end

  # Phantom-prepared conclusion (web3), parallel to prepare/confirm_lock_time.
  # Sets the on-chain conclusion timestamp; after it passes, the lock time is
  # final (set_contest_lock_time rejects). Mirrors starts_at handling.
  def prepare_conclusion_time
    return render json: { success: false, error: "Phantom session required" }, status: :forbidden unless onchain_session?

    rescue_and_log(target: @contest) do
      raise "Contest is not onchain" unless @contest.onchain_verified?
      raise "Phantom wallet required" unless current_user.phantom_wallet?
      raise "Contest already concluded — conclusion time can't change" if @contest.concluded?

      seconds = params[:in_seconds].to_i.clamp(0, 604_800) # up to a week out
      conclude_at = Time.current + seconds.seconds

      result = Solana::Vault.new.build_set_contest_conclusion_time(
        @contest.slug, conclude_at.to_i, admin_pubkey: current_user.web3_solana_address
      )

      render json: { success: true, serialized_tx: result[:serialized_tx], conclusion_timestamp: conclude_at.to_i }
    end
  rescue StandardError => e
    render json: { success: false, error: e.message }, status: :unprocessable_entity
  end

  def confirm_conclusion_time
    rescue_and_log(target: @contest) do
      raise "Wallet not linked" unless current_user.web3_solana_address.present?
      ts = params[:conclusion_timestamp].to_i
      raise "Missing conclusion timestamp" unless ts.positive?

      tx_signature = broadcast_contest_time!("set_contest_conclusion_time", ts)

      # Chain is master — mirror concludes_at only after the on-chain TX confirms.
      @contest.update!(concludes_at: Time.at(ts))

      render json: { success: true, redirect: contest_path(@contest), concludes_at: @contest.concludes_at&.iso8601,
                     tx_signature: tx_signature }
    end
  rescue Solana::Vault::UnsafeCosignError, Solana::Cosign::WireRejected => e
    render_contest_time_rejection(e)
  rescue StandardError => e
    render json: { success: false, error: contest_time_failure_message(e) }, status: :unprocessable_entity
  end

  def jump
    rescue_and_log(target: @contest) do
      @contest.jump!
      redirect_to @contest, notice: "Contest jumped! Results simulated and settled."
    end
  rescue StandardError => e
    redirect_to @contest || contests_path, alert: e.message
  end

  def reset
    rescue_and_log(target: @contest) do
      @contest.reset!
      redirect_to contests_path, notice: "Contest reset!"
    end
  rescue StandardError => e
    redirect_to contests_path, alert: e.message
  end

  def simulate_batch
    count = params[:count].to_i
    count = 5 if count <= 0

    rescue_and_log(target: @contest) do
      simulated = @contest.simulate_games!(count)
      redirect_to @contest, notice: "Simulated #{simulated} game(s)."
    end
  rescue StandardError => e
    redirect_to @contest || contests_path, alert: e.message
  end

  # Reclaim on-chain rent (close_contest). The program only allows close once
  # the Contest PDA is in a terminal state (Settled or Cancelled — error 6005
  # otherwise), so we gate on the same.
  #
  # CLOSE_CONTEST needs 2, so the server signs its half and queues the
  # rest for a Phantom cosign in the Treasury, as cancel_onchain does.
  def close_onchain
    rescue_and_log(target: @contest) do
      raise "Contest must be settled or cancelled before closing on-chain" unless @contest.settled? || @contest.onchain_cancelled?
      raise "Contest is already closed on-chain" if @contest.onchain_closed?

      queue_close_cosign!
    end
  rescue StandardError => e
    redirect_to @contest || contests_path, alert: e.message
  end

  # Cancel an open contest + refund the creator's prize pool (cancel_contest,
  # 2-of-3). Builds a partially-signed TX and queues it for cosign in the
  # Treasury (mirrors Contest#settle_onchain!). The creator MUST be the
  # authoritative on-chain creator — the program constrains
  # creator_token_account.authority == contest.creator — so read it off-chain
  # rather than trusting contest.user.solana_address.
  def cancel_onchain
    rescue_and_log(target: @contest) do
      raise "Contest is not on-chain" unless @contest.onchain?
      raise "Only open contests can be cancelled" unless @contest.open?
      raise "Contest is already cancelled" if @contest.onchain_cancelled?

      vault = Solana::Vault.new
      onchain = vault.read_contest(@contest.slug)
      raise "Could not read on-chain contest" unless onchain
      creator_pubkey = onchain[:creator]
      raise "On-chain creator unavailable" if creator_pubkey.blank?

      result = vault.build_cancel_contest(
        @contest.slug,
        creator_pubkey: creator_pubkey,
        cosigner_pubkey: Solana::Config::MULTISIG_COSIGNER
      )

      PendingTransaction.create!(
        tx_type: "cancel_contest",
        serialized_tx: result[:serialized_tx],
        target: @contest,
        initiator_address: Solana::Keypair.admin.to_base58,
        metadata: { creator: creator_pubkey }.to_json
      )

      redirect_to admin_pending_transactions_path,
        notice: "Cancel queued for cosign — refunds #{creator_pubkey[0..7]}… in the Treasury."
    end
  rescue StandardError => e
    redirect_to @contest || contests_path, alert: e.message
  end

  private

  # The v0.26 close: one queued row per contest, so a second press does not
  # stack a second cosign.
  def queue_close_cosign!
    existing = PendingTransaction.find_by(target: @contest, tx_type: "close_contest", status: "pending")
    if existing
      return redirect_to admin_pending_transactions_path,
                         notice: "Close is already waiting for a cosign in the Treasury."
    end

    result = Solana::Vault.new.build_close_contest(@contest.slug,
                                                   cosigner_pubkey: Solana::Config::MULTISIG_COSIGNER)
    PendingTransaction.create!(
      tx_type: "close_contest",
      serialized_tx: result[:serialized_tx],
      target: @contest,
      initiator_address: Solana::Keypair.admin.to_base58,
      metadata: {}.to_json
    )
    redirect_to admin_pending_transactions_path,
                notice: "Close queued for cosign — reclaims rent to the treasury once co-signed in the Treasury."
  end

  # Gate for TEST_ACTIONS. Runs after require_admin, so only an admin reaches
  # it; a refusal is a flash on the contest page and changes nothing.
  def refuse_test_action
    reason =
      if !AppFlags.test_scaffolding?
        TEST_ACTIONS_OFF_MESSAGE
      elsif !AppFlags.test_scaffolding_permitted?
        TEST_ACTIONS_PRODUCTION_MESSAGE
      else
        TEST_ACTION_REFUSALS[@contest.test_action_refusal(action_name)]
      end
    redirect_to contest_path(@contest), alert: reason if reason
  end

  RETIRED_FORMAT_MESSAGE = "This contest's format is retired. Its page and results stay readable; it takes no entries, picks or grading.".freeze

  def refuse_retired_format
    return unless @contest.retired_format?

    respond_to do |format|
      format.html { redirect_to contest_page_path(@contest), alert: RETIRED_FORMAT_MESSAGE }
      format.any { render json: { success: false, error: RETIRED_FORMAT_MESSAGE }, status: :unprocessable_entity }
    end
  end

  # The same refusal Contest#grade! raises, answered here so it reaches the
  # admin as a message and is not logged as an error. The model guard stays
  # the floor for every other caller.
  CANCELLED_GRADE_MESSAGE = Contest::CANCELLED_GRADE_MESSAGE

  def refuse_cancelled_grade
    return unless @contest.cancelled?

    respond_to do |format|
      format.html { redirect_to contest_page_path(@contest), alert: CANCELLED_GRADE_MESSAGE }
      format.any { render json: { success: false, error: CANCELLED_GRADE_MESSAGE }, status: :unprocessable_entity }
    end
  end

  # Entry-time age gate (ENABLE_AGE_GATE). When the gate is on and this user
  # hasn't verified their DOB, refuse the entry BEFORE any payment and hand the
  # client an `age_required` blocker so its hold-to-confirm flow pops the DOB
  # modal (ahead of the Get Entry Tokens / balance modal). Returns true when it
  # rendered a block (caller `return if render_age_gate_required`), false to
  # let the entry proceed. AgeVerificationsController is the only writer; this
  # is the authoritative server-side guard.
  def render_age_gate_required
    return false unless age_verification_pending?

    render json: {
      success: false,
      age_required: true,
      blocker: { reason: "age_required" },
      error: "Please verify your age before entering."
    }, status: :unprocessable_entity
    true
  end

  # Build the post-confirm seeds payload for the entry-confirm JSON responses
  # in #enter (managed wallet) and #confirm_onchain_entry (Phantom direct).
  # Reads the seeds awarded for this entry's number off-chain (Season schedule
  # mirror) plus the user's current lifetime seeds via sync_balance, derives
  # the level, then handles the post-confirm fanout housekeeping:
  #
  #   1. `Rails.logger.info "[entry][confirmed] path=… seeds_earned=… …"` so
  #      production debugging has a grep-able trail (pair with the
  #      `[state-fanout][seeds]` console line on the client).
  #   2. invalidate_seeds_cache + invalidate_wallet_balance_cache so the next
  #      page render sees fresh chain state without waiting out the 60s TTL.
  #      The balance drop takes BOTH currency keys because the pill renders
  #      their SUM — see #invalidate_wallet_balance_cache.
  #
  # Returns `{ seeds_earned:, seeds_total:, seeds_level: }` for splat into
  # the JSON response.
  # Post the "🎉 <name> joined the contest" announcement to the contest chat
  # on a user's FIRST confirmed entry. Idempotent (Message.announce_join! is a
  # no-op for an already-announced user) so re-confirms / the 3-entries-per-user
  # allowance never double-post, and chat-disabled contests get nothing. The
  # Message's after_create_commit broadcast handles real-time delivery — no new
  # cable plumbing here. Best-effort: a chat hiccup must not fail the entry that
  # already confirmed (Message.announce_join! rescues internally).
  def announce_contest_join(entry)
    return unless entry&.user
    Message.announce_join!(contest: @contest, user: entry.user)
  end

  # Does this session owe a WALLET SIGNATURE before a paid on-chain entry can be
  # signed at all? Returns the Web3StepUpPolicy (so a caller can render its
  # payload) or nil.
  #
  # ONE definition, TWO callers, deliberately: #enter refuses on it, and
  # #check_funding declines to answer on it. They are the same gate a player
  # walks a second apart — the pre-check fires at hold-START and #enter at
  # hold-COMPLETE — and when only #enter knew this rule its refusal was
  # unreachable, because the pre-check aborted the hold into Get USDC first.
  # Two copies of a rule two gates share is how they end up disagreeing.
  #
  # Both narrowing clauses are load-bearing and each has a test that goes red
  # without it (test/controllers/web3_step_up_entry_guard_test.rb):
  #   - it ASKS Web3StepUpPolicy rather than re-deriving the population, so the
  #     entry path and the auth path cannot drift into two answers; and
  #   - it fires only when there is NO custodial keypair to sign with. A COMBO
  #     account (managed + linked wallet) owes an advisory step-up and still
  #     enters — Entries::ManagedEntry#fund! deliberately signs and spends from
  #     the wallet the server holds — and a FREE contest signs nothing at all.
  # RPC-FREE (Web3StepUpPolicy reads columns and a session flag), so it is safe
  # to ask on either path and costs nothing to ask twice.
  def entry_step_up_refusal
    return nil unless @contest&.onchain? && @contest.entry_fee_cents.to_i.positive?
    return nil if current_user.blank? || current_user.managed_wallet?

    policy = Web3StepUpPolicy.new(current_user, session_mode: wallet_context.mode)
    policy.required? ? policy : nil
  end

  # Authoritative funding capability for #check_funding — returns
  # [fundable_bool, method] where method is "token" | "usdc" | "usdt" | nil.
  # Mirrors the entry funding priority (Entries::ManagedEntry#fund! for web2,
  # #prepare_entry for web3): entry token first, then USDC, then — web3 only —
  # USDT. Reads BALANCES FRESH off-chain (Solana::Vault#fetch_wallet_balances is
  # always a live RPC; the 60s navbar cache is deliberately NOT trusted here),
  # and the token read is fresh too (the caller busts the entry-tokens cache).
  #   - SIGNER address: web3 (Phantom) session funds from web3_solana_address;
  #     web2 / managed funds from web2_solana_address (the SAME address the
  #     server signs the entry with — see Entries::ManagedEntry#fund!).
  #   - USDC: web3 always; web2 only behind the ENABLE_WEB2_USDC_ENTRY flag.
  #   - USDT: web3 only, and only on an accepts_usdt contest (web2 never holds
  #     USDT — payouts are USDC).
  # ONE POPULATION NEVER REACHES HERE, and the omission is the point: an account
  # whose only wallet is self-custody has no web2 address for this method to
  # price, so it used to fall out at the `address.blank?` guard below as
  # [false, nil] — a funding verdict reached without reading a balance, which
  # the board showed as Get USDC. #check_funding now hands that account to
  # #entry_step_up_refusal instead, because what it owes is a signature.
  def entry_funding_status
    fee_cents = @contest.entry_fee_cents.to_i
    return [true, nil] if fee_cents <= 0 # free contest — nothing to fund

    web3    = onchain_session?
    address = web3 ? current_user.web3_solana_address : current_user.web2_solana_address
    return [false, nil] if address.blank?

    # 1. Entry token (incl. seed-earned free entries), scoped to the SIGNER addr.
    return [true, "token"] if current_user.next_unconsumed_entry_token_for(address).present?

    # USDC is a funding path for web3 always; for web2 only behind the flag.
    usdc_fundable = web3 || AppFlags.web2_usdc_entry?

    # FRESH authoritative balance read — never the 60s cache. FAIL-OPEN ON A READ
    # FAILURE: read with raise_on_read_error so a
    # transient getTokenAccountsByOwner flake RAISES rather than masquerading as
    # $0. On a read failure, fail OPEN whenever a balance funding path is even
    # possible — false-blocking a funded user is the regression; the atomic
    # on-chain enter is the self-protecting authority (it succeeds for a funded
    # wallet, 0x1-then-Top-Up for a genuine $0). When NO balance path exists
    # (web2 with the flag off and no token), there is nothing to fail open TO, so
    # stay not-fundable.
    begin
      balances = Solana::Vault.new.fetch_wallet_balances(address, raise_on_read_error: true)
    rescue Solana::Client::RpcError
      return [usdc_fundable, nil]
    end
    usdc_cents = dollars_to_cents(balances[:usdc])
    usdt_cents = dollars_to_cents(balances[:usdt])

    # 2. USDC — web3 always; web2 only behind the kill-switch flag.
    return [true, "usdc"] if usdc_fundable && usdc_cents >= fee_cents

    # 3. USDT — web3 only, contest must accept it on-chain.
    return [true, "usdt"] if web3 && @contest.accepts_usdt? && usdt_cents >= fee_cents

    [false, nil]
  end

  # uiAmount dollars (Float | Integer | nil from #fetch_wallet_balances) →
  # integer cents. BigDecimal so on-chain money is never compared through float
  # drift; nil (mint unconfigured / no ATA) → 0, and we FLOOR — both fail closed
  # so a missing or sub-cent balance can never read as enough to fund.
  def dollars_to_cents(dollars)
    Entries::ManagedEntry.dollars_to_cents(dollars)
  end

  # The seeds triple for a success response, plus the side effects of a
  # confirmed entry (level-up nudge, log line, navbar cache drop). The work is
  # Entries::PostEntryEffects, shared with the agent API's entry endpoint.
  def post_entry_seeds_payload(entry, path:, tx_signature:, token_consumed: nil)
    Entries::PostEntryEffects.call(entry: entry, user: current_user, contest: @contest, path: path,
                                   tx_signature: tx_signature, token_consumed: token_consumed)
  end

  # Renders the JSON error response for every entry-flow endpoint (enter,
  # prepare_entry, confirm_onchain_entry). Runs the raw exception through
  # Solana::ErrorInterpreter so the client gets a structured `blocker` it
  # can route through the same showEligibilityBlockerModal dispatcher the
  # preflight check uses. When the interpreter flags log:true (currently
  # 0xbbb / AccountDidNotDeserialize — IDL drift signal), the exception is
  # escalated to Rails.logger.error so ops sees it; rescue_and_log has
  # already persisted an error_logs row with the full backtrace.
  def render_entry_error(exception, payment_code: nil)
    # rescue_and_log persists an error_logs row for any fault raised INSIDE its
    # block (and sets @_error_logged). But the entry endpoints (enter,
    # prepare_entry, confirm_onchain_entry) do guard/auth work BEFORE that block
    # — a fault there would reach here unlogged. capture_unlogged closes that gap
    # without double-logging the rescue_and_log path. (Operator directive: every
    # endpoint records failures to ErrorLog.)
    capture_unlogged(exception, parent: @contest)
    return render_rpc_deadline(exception) if exception.is_a?(Solana::Deadline::Exceeded)
    # Thread the viewer's wallet mode so a web2/managed USDC entry that 6002s
    # on-chain (underfunded ATA) routes to the no_funding/web2 Top Up modal, not
    # the web3 deposit/currency picker. web3 (Phantom) sessions stay unchanged.
    result = Solana::ErrorInterpreter.interpret(exception, contest: @contest, mode: wallet_context.mode)
    Rails.logger.error("[entry][escalate] #{exception.class}: #{exception.message}") if result[:log]

    if request.format.json?
      copy = result[:blocker] ? {} : payment_failure_copy(exception, payment_code)
      render json: { success: false, error: result[:message], blocker: result[:blocker], **copy },
             status: :unprocessable_entity
    else
      redirect_to contests_path, alert: result[:message]
    end
  end

  # ── Phantom contest-create helpers ─────────────────────────────────────────

  # The slug guard's message, which serves two readers with opposite needs.
  #
  # A slug held by a REAL contest is a naming collision, and "pick another" is
  # the whole answer. A slug held by a `pending` row is a STRAND — a create
  # whose broadcast never landed — and it CLEARS ITSELF: Contests::PendingReconciler
  # deletes a pending row whose Contest PDA is absent on its next sweep, which
  # releases the slug.
  #
  # Giving both readers the bare "already exists" is literally true and leaves
  # the second one stuck: they have just been told their contest failed, and the
  # app's next sentence says the thing that failed is in the way, with no
  # indication that waiting fixes it. The phrase is kept in both branches so the
  # refusal still reads the same to anything matching on it; only the strand
  # branch adds the way out.
  #
  # Returns nil when the slug is free.
  def slug_taken_message(slug)
    existing = Contest.find_by(slug: slug)
    return nil if existing.nil?
    return "A contest with that slug already exists" unless existing.pending?

    "A contest with that slug already exists, but it never finished being created — " \
    "no payment was taken. It clears automatically within about 15 minutes; try again " \
    "then, or use a different slug now."
  end

  def render_create_error(msg)
    render json: { success: false, error: msg }, status: :unprocessable_entity
  end

  # Persist an ErrorLog for an exception rescued OUTSIDE rescue_and_log (the
  # create/finalize flows, the entry-flow pre-block guards, the stamp/recover
  # endpoints) so every endpoint's failures land in ErrorLog per the operator
  # directive. No-op when rescue_and_log already logged this request
  # (@_error_logged) so we never double-log. Attaches optional target/parent
  # context (using slugs, matching rescue_and_log). The caller still renders /
  # raises as before — this only records.
  def capture_unlogged(exception, target: nil, parent: nil)
    return if @_error_logged

    log = create_error_log(exception)
    if target
      log.target = target
      log.target_name = target.slug
    end
    if parent
      log.parent = parent
      log.parent_name = parent.slug
    end
    log.save! if target || parent
    @_error_logged = true
    log
  end

  def build_unpersisted_contest_from_params
    Contest.new(contest_params).tap do |c|
      config = c.format_config
      c.entry_fee_cents = config[:entry_fee_cents]
      c.max_entries     = config[:max_entries]
      c.status          = :open
      # A multi-week contest is played on ONE span slate holding every week's
      # games. Resolving it here means slate_id stays a plain scalar FK and the
      # frozen per-team turf_score on that slate is what prices and settles.
      span = resolve_span_slate(c)
      c.slate_id = span.id if span
      c.starts_at       ||= default_start_for_slate(c.slate)
      c.season_id       ||= SeasonConfig.current_season_id
    end
  end

  # Resolve the operator's "N weeks from this anchor" into the ONE span slate the
  # contest is played on, building it if it doesn't exist yet.
  #
  # Nfl::BuildSpanSlate RAISES on a gap or a missing week rather than returning a
  # shorter span. That matters: a silently-truncated span was minted on-chain
  # with three-week fees and a three-week prize pool, then scored as one week.
  # `span_slate_error` carries the message so #create can refuse.
  #
  # A span of 1 returns nil, leaving the plain slate_id select untouched.
  def resolve_span_slate(contest)
    span = params.dig(:contest, :week_span).to_i
    return nil if span <= 1

    anchor = Slate.find_by(id: params.dig(:contest, :slate_id)) || contest.slate
    return nil if anchor.nil? || anchor.week.blank?

    # The COLUMN, via Slate#season_year, not a name regex. This is the entry point to
    # the span lookup `slates-sport-year` converted to columns, so parsing the name here
    # would leave the rename half-done — and the old `/\b(\d{4})\b/` was unbounded, so a
    # slate named "Week 1234" read as year 1234. #season_year is bounded to 20xx and
    # falls back to the name only when the column is null.
    year = anchor.season_year || Time.current.year
    weeks = (anchor.week...(anchor.week + span)).to_a

    # THE SPAN FOLLOWS THE ANCHOR'S SEASON, and omitting that is not a
    # defaulting nicety — it silently builds a DIFFERENT contest.
    #
    # Week numbers repeat within a year, so weeks [3,4] name two different sets
    # of games depending on the season. Before slates carried `season_type`,
    # this line was unreachable for a preseason anchor BY ACCIDENT: preseason
    # slates had `week: nil`, and the guard above returns nil on a blank week.
    # Giving them a real week removed that accident, so the season has to be
    # asked for explicitly or the operator picks "Preseason Week 3", gets a span
    # of REGULAR weeks 3-4 — unplayed games — and #create mints it on-chain
    # while `c.slate_id = span.id` silently replaces the slate they chose.
    Nfl::BuildSpanSlate.call(year: year, weeks: weeks, season_type: anchor.season_type)
  rescue Nfl::BuildSpanSlate::Error => e
    @span_slate_error = e.message
    nil
  end

  # Reconstruct an unpersisted Contest from the signed create payload so its
  # #onchain_params reproduce the exact instruction data #create built (fees,
  # max_entries, payouts, prize_pool, lock_timestamp). Used by #rebuild_create_tx
  # to re-issue the TX over a fresh blockhash without trusting client values.
  def build_contest_from_payload(payload)
    Contest.new(
      name:         payload[:name],
      slug:         payload[:slug],
      slate_id:     payload[:slate_id],
      contest_type: payload[:contest_type],
      starts_at:    payload[:starts_at],
      entry_fee_cents: payload[:entry_fee_cents],
      max_entries:     payload[:max_entries],
      status:          :open,
      season_id:       payload[:season_id]
    )
  end

  # The row #finalize writes AHEAD of the broadcast (step 1). It carries every
  # field the finished contest needs except the one that cannot be known yet —
  # the transaction signature — so the promote after verification is a status
  # flip and nothing more, and every column-level failure happens BEFORE the
  # creator's money moves.
  #
  # `status: :pending` is deliberate and is not a new state: `pending` is the
  # contests.status column default and the first member of the enum, and until
  # this method nothing ever left a row resting there. A `pending` contest is
  # invisible to ContestsController#index and to ProofOfReservesController,
  # both of which filter `status: [:open, :settled]` — so an unverified contest
  # cannot appear in a listing or be counted as a reserve.
  #
  # `skip_onchain_callback = true` IS THE MOST IMPORTANT LINE IN THIS METHOD.
  # Contest's after_create (contest.rb:70) fires the SERVER-FUNDED create path
  # unless it is suppressed — a second `create_contest` broadcast paid from the
  # HOUSE wallet. A write-ahead row saved without this would turn a fix for one
  # stranded payment into a double spend. Two other guards happen to cover it
  # (`onchain?` is true because the row carries the PDA, and `create_onchain!`
  # returns early on the same test), but redundancy is not a reason to leave the
  # intent implicit: this row opts out ON PURPOSE, and says so.
  # Pinned by test/controllers/contests_finalize_write_ordering_test.rb.
  def build_pending_contest(payload, derived_pda_b58)
    Contest.new(
      name:                       payload[:name],
      slug:                       payload[:slug],
      slate_id:                   payload[:slate_id],
      contest_type:               payload[:contest_type],
      starts_at:                  payload[:starts_at],
      locks_at_date_selected:     payload[:locks_at_date_selected],
      locks_at_time_selected:     payload[:locks_at_time_selected],
      locks_at_timezone_selected: payload[:locks_at_timezone_selected],
      entry_fee_cents:            payload[:entry_fee_cents],
      max_entries:                payload[:max_entries],
      status:                     :pending,
      user:                       current_user,
      onchain_contest_id:         derived_pda_b58,
      season_id:                  payload[:season_id],
      # Purely presentational, and deliberately absent from
      # #build_contest_from_payload above: that builder's contest exists only
      # to compute onchain_params and the season check, and coming_soon reaches
      # neither. This is the builder whose contest is SAVED, so this is where
      # it has to land.
      #
      # `|| false` IS LOAD-BEARING, NOT DEFENSIVE TIDINESS. A token minted
      # before this field shipped carries no `coming_soon` key at all, and the
      # column is NOT NULL — an explicitly-assigned nil goes into the INSERT
      # rather than falling back to the column default, so a legacy payload
      # raises PG::NotNullViolation on save. That raise USED to happen after
      # the broadcast and strand the creator's prize pool; since the
      # write-ahead reordering it happens before the money moves and costs
      # nothing but an error message. Keep the fallback anyway — a clean
      # refusal beats a 500 either way.
      # Pinned by test/controllers/contests_legacy_create_token_test.rb.
      coming_soon:                payload[:coming_soon] || false,
      # The create_contest TX about to be broadcast was built from
      # onchain_params, which funds entry_fee_by_currency slot 1 (USDT)
      # alongside slot 0.
      accepts_usdt:               true
    ).tap { |c| c.skip_onchain_callback = true }
  end

  # Step 6 of #finalize. A banner is cosmetic; the contest it hangs on is money.
  # An S3 upload of a user-supplied file is the likeliest thing in the method to
  # fail, so it runs last and swallows its own failure — the alternative is
  # telling a user their contest failed when it is live, funded, and merely
  # missing a picture. Logged against the contest so it is still diagnosable.
  # Upload the create form's banner NOW, unattached, and hand back its signed id
  # for the params_token. Returns nil when no file was sent.
  #
  # NEVER FATAL. A contest whose image failed to upload is a contest with no
  # image; refusing to build the transaction over it would cost the operator the
  # whole flow for the least important field on the form. Logged, never raised —
  # the same rule the attach side has always followed.
  def stash_contest_banner
    file = params.dig(:contest, :contest_image)
    return nil if file.blank? || !file.respond_to?(:tempfile)

    ActiveStorage::Blob.create_and_upload!(
      io: file.tempfile,
      filename: file.original_filename,
      content_type: file.content_type
    ).signed_id
  rescue StandardError => e
    Rails.logger.error("[ContestsController#create] banner stash failed: #{e.class}: #{e.message}")
    capture_unlogged(e)
    nil
  end

  # THE BANNER NOW ARRIVES AT PREPARE TIME, and the reason is a page death.
  #
  # It used to ride the FINALIZE post as an uploaded File. On the redirect
  # transport — every ordinary mobile browser — the document that held that File
  # is DESTROYED while the wallet signs, and the finalize POST is made by
  # studio-engine's callback page, which has no form and no file input. A File
  # cannot be written to the wallet journal, so the image would have vanished
  # with no error anywhere: a contest created, funded, and silently unbranded.
  #
  # So #create stashes the upload as an unattached blob and binds its signed id
  # to the params_token, and this attaches from whichever source is present.
  # `params[:contest_image]` is still honoured FIRST so a caller that posts the
  # file directly keeps working.
  #
  # A stash whose flow is then abandoned leaves an unattached blob, which is
  # exactly what `ActiveStorage::Blob.unattached` and the framework's purge task
  # exist to sweep.
  def attach_contest_banner(contest, stashed_signed_id = nil)
    source = params[:contest_image].presence || stashed_signed_id.presence
    return if source.blank?

    contest.contest_image.attach(source)
  rescue StandardError => e
    Rails.logger.error(
      "[ContestsController#finalize] banner attach failed for slug=#{contest.slug}: #{e.class}: #{e.message}"
    )
    capture_unlogged(e, target: contest)
  end

  # Returns nil if it's safe to proceed, or an error message string explaining
  # why we should refuse to build a TX. The on-chain checks (PDA existence,
  # wallet USDC balance) make round-trips to devnet, so order them last.
  def onchain_create_precheck(contest, creator)
    # Slug is the manual, globally-unique key — it seeds the on-chain PDA
    # (contest_id = sha256(slug)). Validate the model first so a malformed slug
    # (spaces/uppercase/symbols, > 64 bytes, name > 96 bytes) is rejected before
    # we burn an RPC round-trip or a Phantom signature.
    contest.validate
    if (slug_errors = contest.errors[:slug]).any?
      return "Slug #{slug_errors.first}"
    end
    if (error = contest.errors.full_messages_for(:name).first || contest.errors[:base].first)
      return error
    end

    slug = contest.slug
    return "Slug is required" if slug.blank?
    if (taken = slug_taken_message(slug))
      return taken
    end

    vault   = Solana::Vault.new
    pda_b58 = Solana::Keypair.encode_base58(vault.contest_pda(slug).first)
    if vault.client.get_account_info(pda_b58)&.dig("value")
      # Catches the "stranded contest" case where a prior finalize attempt
      # failed AFTER the on-chain TX succeeded. Anchor's `init` constraint
      # would reject a re-mint anyway — fail loudly here instead of letting
      # the user waste a Phantom signature.
      return "On-chain Contest PDA #{pda_b58.first(8)}… already exists for this slug. Pick a different slug."
    end

    if (season_error = onchain_season_error(contest.season_id, vault: vault))
      return season_error
    end

    insufficient_usdc_error(contest, creator, vault)
  end

  def ensure_onchain_season_ready!(season_id, vault:)
    if (error = onchain_season_error(season_id, vault: vault))
      raise error
    end
  end

  def onchain_season_error(season_id, vault:)
    sid = season_id.to_i
    return "No active season configured. Set one at /admin/seasons before creating on-chain contests." if sid.zero?

    season = vault.get_season(sid)
    return nil if season.present? && season[:season_id].to_i == sid
    if season.present?
      return "Season #{sid} returned on-chain season #{season[:season_id].inspect}. Set a valid season at /admin/seasons before creating on-chain contests."
    end

    "Season #{sid} is not initialized on-chain. Set a valid season at /admin/seasons before creating on-chain contests."
  rescue StandardError => e
    Rails.logger.warn(
      "[ContestsController#onchain_season_error] season_id=#{sid} unreadable " \
      "error=#{e.class}: #{e.message}"
    )
    "Season #{sid} is not readable on-chain. Set a valid season at /admin/seasons before creating on-chain contests."
  end

  def onchain_season_options_for_form
    seasons = Array(Solana::Vault.new.list_seasons)
    return seasons if seasons.any?

    current_id = SeasonConfig.current_season_id.to_i
    current_id.positive? ? [{ season_id: current_id, name: "Season #{current_id}" }] : []
  rescue StandardError => e
    Rails.logger.warn(
      "[ContestsController#onchain_season_options_for_form] failed " \
      "error=#{e.class}: #{e.message}"
    )
    current_id = SeasonConfig.current_season_id.to_i
    current_id.positive? ? [{ season_id: current_id, name: "Season #{current_id}" }] : []
  end

  def insufficient_usdc_error(contest, creator, vault)
    prize_cents = contest.guaranteed_prize_cents
    return nil unless prize_cents.positive?

    ata_b58 = Solana::Keypair.encode_base58(
      Solana::SplToken.find_associated_token_address(creator.web3_solana_address, Solana::Config::USDC_MINT).first
    )

    # FRESH read for the create decision — never the 60s-cached display_balance.
    # A nil/failed read (RPC flake, ATA-not-found edge) is NOT treated as a
    # pass and is NOT silently coerced to $0; it's a HARD BLOCK so a doomed TX
    # can't slip through on a transient read failure. We capture the raw read
    # exception separately from a legitimately-empty-but-readable ATA.
    read_error  = nil
    balance_info = begin
      vault.client.get_token_account_balance(ata_b58)
    rescue StandardError => e
      read_error = e
      nil
    end

    if read_error || balance_info.nil?
      Rails.logger.warn(
        "[ContestsController#insufficient_usdc_error] USDC balance read FAILED " \
        "ata=#{ata_b58} user=#{creator.id} prize_cents=#{prize_cents} " \
        "error=#{read_error&.class}: #{read_error&.message}"
      )
      return "We couldn't verify your USDC balance right now — please try again in a moment."
    end

    balance_units = balance_info.dig("value", "amount").to_i # raw base units; integers on both sides below
    Rails.logger.info(
      "[ContestsController#insufficient_usdc_error] USDC balance read " \
      "ata=#{ata_b58} user=#{creator.id} balance_units=#{balance_units} prize_cents=#{prize_cents}"
    )
    return nil if balance_units >= Solana::Config.cents_to_base_units(prize_cents)

    "Insufficient USDC: prize pool needs $#{format('%.2f', prize_cents / 100.0)}, " \
      "your wallet has #{helpers.dollars(Solana::Config.base_units_to_dollars(balance_units).floor(2))}. " \
      "Top up or pick a smaller tier."
  end

  # Signed payload used to round-trip form params from #create → Phantom → #finalize
  # without trusting the client's re-posted values. JSON serialization downgrades
  # symbol keys to strings — #verify wraps the result in HashWithIndifferentAccess.
  # `banner_signed_id` is an ActiveStorage signed id, or nil. It rides the SIGNED
  # token for the same reason every other field does: #finalize rebuilds from the
  # payload, not from params, so anything not in here is silently dropped between
  # the operator picking a file and the row being written.
  def sign_onchain_create_payload(contest, creator, banner_signed_id = nil)
    payload = {
      contest_image_id:           banner_signed_id,
      slug:                       contest.slug,
      name:                       contest.name,
      slate_id:                   contest.slate_id,
      contest_type:               contest.contest_type,
      starts_at:                  contest.starts_at&.iso8601,
      locks_at_date_selected:     contest.locks_at_date_selected,
      locks_at_time_selected:     contest.locks_at_time_selected,
      locks_at_timezone_selected: contest.locks_at_timezone_selected,
      entry_fee_cents:            contest.entry_fee_cents,
      max_entries:                contest.max_entries,
      season_id:                  contest.season_id,
      # The create form's Coming Soon toggle. It has to ride the SIGNED token
      # like every other field: #finalize rebuilds the contest from this
      # payload, not from params, so anything missing here is silently dropped
      # between the operator ticking the box and the row being written.
      coming_soon:                contest.coming_soon,
      user_id:                    creator.id,
      creator_pubkey:             creator.web3_solana_address
    }
    Rails.application.message_verifier(ONCHAIN_CREATE_TOKEN_KEY)
         .generate(payload, expires_in: ONCHAIN_CREATE_TOKEN_TTL)
  end

  def verify_onchain_create_payload(token)
    Rails.application.message_verifier(ONCHAIN_CREATE_TOKEN_KEY)
         .verify(token)
         .with_indifferent_access
  end

  ONCHAIN_BUNDLE_TOKEN_KEY = :onchain_contest_bundle
  ONCHAIN_BUNDLE_TOKEN_TTL = 10.minutes

  # Bundle token is narrower than the generic create token — the bundle
  # `key` selects the full spec server-side from ContestBundle::ALL, so the
  # token only needs to bind (key, slug, user, pubkey) to the issued TX.
  def sign_bundle_payload(key, contest, creator)
    Rails.application.message_verifier(ONCHAIN_BUNDLE_TOKEN_KEY)
         .generate({
           key:            key,
           slug:           contest.slug,
           season_id:      contest.season_id,
           user_id:        creator.id,
           creator_pubkey: creator.web3_solana_address
         }, expires_in: ONCHAIN_BUNDLE_TOKEN_TTL)
  end

  def verify_bundle_payload(token)
    Rails.application.message_verifier(ONCHAIN_BUNDLE_TOKEN_KEY)
         .verify(token)
         .with_indifferent_access
  end

  # ── End Phantom contest-create helpers ─────────────────────────────────────

  # OPSEC-010: semantic verification of a confirmed Solana transaction.
  # Delegates to Solana::TxVerifier, which fetches the TX from chain and
  # asserts the instruction is the one we expected (program ID + Anchor
  # discriminator + optional signer + optional writable PDA). Prevents
  # `params[:tx_signature]` from being any successful TX the attacker has
  # ever seen — it has to be the create_contest/enter/settle/etc. for the
  # expected contest/entry/pubkey.
  #
  # `instruction:` is required; `signer:` and `writable:` are optional but
  # every production caller should pass both.
  # THE SERVER BROADCASTS A CONTEST TIME CHANGE (server-broadcasts-contest-lock).
  #
  # Two shapes of request, one verification:
  #
  #   signed_tx     the Phantom-signed wire (base64) from lock_contest.js. The
  #                 server rebuilds what it would have prepared — this contest's
  #                 PDA, THIS timestamp, the signed-in operator as the admin
  #                 signer, the bot as fee payer — and `Cosign::Expectation`
  #                 refuses anything else (WireRejected) before the bot signs.
  #                 Then it simulates (the PROGRAM's own error comes back as
  #                 SimulationFailed), broadcasts over the credentialed RPC and
  #                 waits for `confirmed`. Arbitrary bytes never leave.
  #   tx_signature  LEGACY: a page loaded before this deploy still broadcasts
  #                 from the browser and posts only the signature, and an
  #                 operator who broadcast out-of-band has nothing else. Kept so
  #                 neither strands a lock that already landed.
  #
  # Either way the landed transaction is then verified on chain (OPSEC-010:
  # the named instruction, signed by this operator, writing this contest's
  # PDA) before the caller mirrors anything. Returns the signature.
  def broadcast_contest_time!(instruction, timestamp)
    admin_pubkey = current_user.web3_solana_address
    vault = Solana::Vault.new
    signed_tx = params[:signed_tx].to_s

    tx_signature =
      if signed_tx.present?
        expectation = vault.contest_time_expectation(instruction, @contest.slug, timestamp, admin_pubkey: admin_pubkey)
        vault.cosign_and_broadcast_contest_time(
          signed_tx,
          expectation: expectation,
          before_send: lambda { |signature|
            # The only record of the on-chain effect until the mirror below
            # lands; a crash in between must be findable from the logs.
            Rails.logger.warn("[ContestsController##{action_name}] BROADCAST #{instruction} " \
                              "contest=#{@contest.slug} ts=#{timestamp} sig=#{signature}")
          }
        )
      else
        params[:tx_signature].presence || raise("Signed transaction required")
      end

    contest_pda_b58 = Solana::Keypair.encode_base58(vault.contest_pda(@contest.slug).first)
    verify_solana_transaction!(tx_signature, instruction: instruction, signer: admin_pubkey,
                                             writable: contest_pda_b58)
    tx_signature
  end

  # A wire that is not the transaction this server built. The reason code goes
  # to the log only (it tells an attacker which check tripped); the operator
  # gets the remedy.
  def render_contest_time_rejection(error)
    Rails.logger.warn("[ContestsController##{action_name}] rejected contest time wire: " \
                      "#{error.respond_to?(:reason) ? error.reason : error.class.name}: #{error.message}")
    render json: { success: false,
                   error: "Signed transaction did not match what this server prepared. Close this and try again." },
           status: :unprocessable_entity
  end

  # THE PROGRAM'S OWN ERROR, NOT A GUESS. A simulation the program refused
  # carries Anchor's log lines ("Error Code: ContestAlreadySettled. Error
  # Message: ..."); surface those to the operator alongside the raw err so a
  # refused lock reads as the reason it was refused. Anything from the send
  # onward names its signature, so the operator can look it up before retrying.
  def contest_time_failure_message(error)
    message = error.message.to_s
    if error.is_a?(Solana::Cosign::SimulationFailed)
      program_lines = error.logs.grep(/Error Code|Error Message|custom program error/i).last(2)
      message = [message, *program_lines].join(" — ") if program_lines.any?
    elsif error.is_a?(Solana::Cosign::Error) && !error.is_a?(Solana::Cosign::PreflightRejected) && error.signature
      message = "#{message} (transaction #{error.signature} may have landed — check it before retrying)" unless message.include?(error.signature)
    end
    message
  end

  def verify_solana_transaction!(signature, instruction:, signer: nil, writable: nil)
    Solana::TxVerifier.verify!(
      signature: signature,
      instruction_name: instruction,
      signer_pubkey: signer,
      writable_pubkey: writable
    )
  rescue Solana::TxVerifier::NotFound
    raise # keeps its class: recovery reads it as "ask again", not "failed"
  rescue Solana::TxVerifier::VerificationError => e
    raise EntryVerifyRefused, e.message
  end

  # The verifier READ the transaction and refused it. A RuntimeError, as the
  # bare `raise e.message` this replaced was, so every caller that rescued that
  # still does; #recover_pending_entry tells it apart from every fault that is
  # not a verdict (recovery-never-fails-landed-entries).
  class EntryVerifyRefused < RuntimeError; end

  # Shared on-chain entry confirmation, used by BOTH the live confirm path
  # (#confirm_onchain_entry) and the crash-recovery path (#recover_pending_entry).
  # Server-DERIVES the entry PDA from (contest slug, the session wallet, this
  # entry's entry_number) — never trusts a client-supplied PDA — asserts the
  # signature is a genuine `enter_contest` IX signed by this user and writing
  # to that derived PDA (OPSEC-010 / Lazarus audit #1), then activates the
  # entry. Keeping both callers on this one method stops the recovery path
  # from ever drifting back to the unverified-signature critical it just
  # closed. Returns the server-derived entry PDA (base58).
  #
  # `expected_entry_pda:` — the live path passes the client-supplied PDA to
  #   cross-check (mismatch raises, matching the prior inline guard); the
  #   recovery path omits it (default `false` = skip the cross-check) since it
  #   has no trustworthy client PDA — re-deriving is the whole point. A real
  #   PDA is always a non-empty base58 string, so `false` is an unambiguous
  #   "not provided" sentinel.
  # `entry_token_pda:` — the EntryTokenAccount #prepare_entry chose for this
  #   entry, read back from the PendingTransaction (never the client). Present
  #   means the broadcast must prove an `enter_contest_with_token`; absent, the
  #   `enter_contest` transfer. Verifying the WRONG instruction name would accept
  #   a signature that never moved the funding this entry was priced with.
  # `vault:` — lets a caller reuse an already-instantiated Solana::Vault.
  # The EntryTokenAccount #prepare_entry recorded for this attempt, or nil when it
  # prepared a currency transfer. The PendingTransaction is the server's own note
  # to itself, so this is the one trustworthy answer to "what funding did we
  # price this entry with" at cosign / verify / recover time. A row from before
  # this task carries no `funding` key at all, and reads nil — the USDC path,
  # which is exactly what those attempts were.
  # SHAPE NOTE: `metadata` is a jsonb column that every writer here fills with
  # `.to_json`, so Postgres holds a JSON *string* scalar and reads come back as a
  # String, not a Hash (this is why PendingTransaction#parsed_metadata parses at
  # all). Accept both rather than betting on one — a row written as a real object
  # would otherwise raise TypeError inside the entry's confirm path.
  def prepared_entry_token_pda(ptx)
    prepared_metadata(ptx)["entry_token_pda"].presence
  end

  # The block height past which the prepared entry can NEVER land, recorded by
  # #prepare_entry from the builder's own answer. Handed to the expectation so
  # the completer checks the deadline BEFORE it broadcasts: an expired wire
  # becomes a Cosign::BlockhashExpired (provably un-sent, rebuild freely)
  # instead of a broadcast that silently never lands.
  #
  # nil for a row prepared before this was stored — the deadline check is then
  # skipped and the flow behaves exactly as it did, so rows in flight across the
  # deploy are unaffected.
  def prepared_last_valid_block_height(ptx)
    prepared_metadata(ptx)["last_valid_block_height"].presence&.to_i
  end

  # A signed, submitted entry transaction: broadcast (or about to be), verdict not
  # yet in. A confirm that finishes, or recover_pending_entry, moves it on.
  def awaiting_verdict_scope
    PendingTransaction.where(tx_type: "enter_contest", status: "submitted").where.not(tx_signature: [nil, ""])
  end

  # ANY ENTRY OF THIS PLAYER'S ON THIS CONTEST, NOT JUST THE CART IN HAND
  # (recovery-never-fails-landed-entries). "Clear picks" abandons the paying
  # cart and the next pick builds a fresh one, so a refusal keyed on the entry
  # let a new cart wire a second payment while the first was still confirming.
  # Same population #find_pending_recovery_ptx hands the board, so the slug the
  # 409 names is one recover_pending_entry will accept from this page.
  def player_broadcast_awaiting_verdict(contest)
    return nil if current_user.web3_solana_address.blank? # never match a row with no initiator

    awaiting_verdict_scope
      .where(initiator_address: current_user.web3_solana_address, target_type: "Entry",
             target_id: contest.entries.where(user_id: current_user.id).select(:id))
      .order(created_at: :desc).first
  end

  # THE STAMP IS CONDITIONAL. Two confirms racing on one prepared row (a double
  # tap, two tabs) used to both `update!` it, and the second signature
  # overwrote the first — so recovery could judge a wire that never landed
  # while the one that did went unrecorded. The database decides: the stamp
  # lands only on a row still open and unsigned (or already carrying this same
  # signature, a resend of identical bytes). A loser raises inside before_send,
  # so its wire is never sent, and #confirm_onchain_entry's rescue answers
  # "still confirming" from the winner's row.
  def stamp_entry_broadcast!(ptx, signature)
    now = Time.current
    # THE ENTRY ROW FIRST (Entry::Payment). This is where a Phantom payment
    # takes the player's in-flight key, so the managed rail and every other
    # cart are refused while it is unresolved. Raising here sends nothing.
    ptx.target.begin_phantom_charge!(signature: signature, wallet: ptx.initiator_address,
                                     last_valid_block_height: prepared_last_valid_block_height(ptx),
                                     prepared_pda: prepared_metadata(ptx)["entry_pda"].presence)
    # Its own savepoint, as update! had: a unique-index collision on the
    # signature must not poison an enclosing transaction.
    stamped = PendingTransaction.transaction(requires_new: true) do
      PendingTransaction
        .where(id: ptx.id, status: %w[pending submitted])
        .where("tx_signature IS NULL OR tx_signature = '' OR tx_signature = ?", signature)
        .update_all(tx_signature: signature, status: "submitted", broadcast_at: now, updated_at: now)
    end
    raise "Entry transaction already stamped by another confirm — nothing sent" unless stamped == 1

    ptx.reload
  end

  # Fail a recovered row only if it still reads as it did when it was judged:
  # open, and carrying the signature the verdict was about. A concurrent
  # confirm that just stamped a blank row, or a recovery that just confirmed
  # it, wins.
  def fail_recovered_entry_ptx(ptx)
    PendingTransaction
      .where(id: ptx.id, status: %w[pending submitted], tx_signature: ptx.tx_signature.presence || [nil, ""])
      .update_all(status: "failed", updated_at: Time.current)
  end

  # A wire stamped by a writer that did not move the entry row (a dyno from
  # before Entry::Payment, during the deploy): bring the row into the machine
  # so the one verdict can judge it. The stamp's own time is kept as the
  # anchor of the wall-clock floor; a stamp with no time is never released by
  # a clock. Refused (another payment is in flight) leaves it for that one.
  def adopt_stamped_wire(entry, ptx)
    return unless entry.cart? && entry.payment_state == "draft" && ptx.status == "submitted" && !entry.entry_number.nil?

    entry.begin_phantom_charge!(signature: ptx.tx_signature, wallet: ptx.initiator_address,
                                last_valid_block_height: prepared_last_valid_block_height(ptx))
    entry.update_columns(payment_submitted_at: ptx.broadcast_at)
  rescue Entry::Payment::InFlight, Entry::Payment::PinMoved
    nil # another payment holds the row, or the cart has since been pinned elsewhere: not this wire's to judge
  end


  # The one answer for "your entry may already be paid for". 202 from confirm
  # (the send happened), 409 from prepare (a second wire is refused). `code` is
  # what the board keys off to hand ptx_slug to recover_pending_entry; the copy
  # never offers a retry, because a retry here is a second payment.
  ENTRY_STILL_CONFIRMING_MESSAGE = "Your entry was sent and is still confirming on Solana. " \
                                   "Refresh in a moment to see it.".freeze

  def render_entry_still_confirming(ptx, status:)
    render json: { success: false, code: "entry_pending", ptx_slug: ptx.slug,
                   error: ENTRY_STILL_CONFIRMING_MESSAGE }, status: status
  end

  # THE ONE ANSWER FOR "this player has a payment unresolved in this contest",
  # on either wallet and any cart. The chain is asked first
  # (Entries::PaymentSettlement), so the answer is never a wall: an attempt that
  # can no longer land returns its cart to draft and this returns false, letting
  # the caller carry on. Otherwise it renders and returns true.
  #
  # `drafts:` also asks about a DRAFT cart whose slot is pinned, because its
  # ticket may exist (an earlier payment landed and the app never learned):
  # `:pinned` any such cart (before a wire is built, before a clear), or
  # `:attempted` only one that once recorded a signature (a ticket cannot exist
  # without one; this keeps an ordinary pick tap off the RPC). A draft cart
  # the chain cannot be read for is refused, not guessed at.
  def render_payment_in_flight(confirmed_as_success: false, drafts: nil)
    return false unless logged_in?

    entry = Entry.payment_in_flight_for(user: current_user, contest: @contest)
    draft = entry.nil?
    entry ||= pinned_draft_cart(drafts)
    return false unless entry

    settled = Entries::PaymentSettlement.call(entry)
    return false if settled.released? || settled.idle?

    if settled.confirmed?
      render_first_payment_landed(entry, as_success: confirmed_as_success)
    elsif draft && settled.unreadable?
      render_payment_check_failed
    else
      render_entry_payment_pending(entry.reload, status: :conflict)
    end
    true
  end

  def payment_precedes_funding?
    Entry.payment_in_flight_for(user: current_user, contest: @contest).present? || pinned_draft_cart(:attempted).present?
  end

  def pinned_draft_cart(drafts)
    return nil if drafts.nil?

    carts = @contest.entries.cart.where(user: current_user, payment_state: "draft")
                    .where.not(wallet_address: nil).where.not(entry_number: nil)
    carts = carts.where.not(payment_signature: nil) if drafts == :attempted
    carts.order(:id).first
  end

  def render_payment_check_failed
    copy = Entries::PaymentCopy.payload(:check_failed)
    return redirect_to(contest_path(@contest), alert: copy[:error]) unless request.format.json?

    response.set_header("Retry-After", Solana::Deadline::RETRY_AFTER.to_s)
    render json: { success: false, **copy }, status: :service_unavailable
  end

  # The retry found the first payment: the player is in and was charged once.
  def render_first_payment_landed(entry, as_success:)
    message = Entries::PaymentCopy.message(:first_payment_landed)
    return redirect_to(contest_path(@contest), notice: message) unless request.format.json?

    body = { redirect: contest_path(@contest), tx_signature: entry.onchain_tx_signature }
    if as_success
      render json: { success: true, message: message, **body }
    else
      render json: { success: false, code: "entry_confirmed", error: message, **body }, status: :conflict
    end
  end

  # 202 from the request that sent it, 409 from one refused because of it.
  # `entry` is what the page hands #entry_payment_status.
  def render_entry_payment_pending(entry, status:)
    copy = unresolved_payment_copy(entry)
    return redirect_to(contest_path(@contest), alert: copy[:error]) unless request.format.json?

    render json: { success: false, **copy, code: copy[:code] == "pending" ? "entry_pending" : "entry_held", entry: entry.slug },
           status: status
  end

  # The sentence for a row still in flight: paid and held; still confirming;
  # or still confirming for longer than any wire lives, which names the
  # support contact instead of promising a check that is not converging.
  def unresolved_payment_copy(entry)
    code = if entry.payment_state == "landed" then :landed
           elsif entry.payment_long_pending? then :pending_long
           else :pending
           end
    Entries::PaymentCopy.payload(code)
  end

  # The sentence for a failure that charged nothing, when the failure is the
  # network's or the chain's and not a rule of the contest. A raw RPC error
  # never reaches the page.
  # `payment_code` is the cause the managed spend itself recorded for THIS
  # attempt; without one the failure came before any send.
  def payment_failure_copy(exception, payment_code)
    network = exception.is_a?(Solana::Client::RpcError) || exception.is_a?(Entries::ManagedEntry::SpendTooLate)
    known = exception.is_a?(Entry::Refusal) && Entries::PaymentCopy::COPY.key?(exception.code)
    return {} unless payment_code || network || known

    Entries::PaymentCopy.payload(payment_code || Entries::PaymentCopy.code_for(exception, sent: false))
  end

  def prepared_metadata(ptx)
    return {} if ptx.nil? || ptx.metadata.blank?

    meta = ptx.metadata
    meta = JSON.parse(meta) if meta.is_a?(String)
    meta.is_a?(Hash) ? meta : {}
  rescue JSON::ParserError => e
    Rails.logger.warn("[entry] unparseable PendingTransaction metadata ptx=#{ptx&.id}: #{e.message}")
    {}
  end

  def verify_and_confirm_onchain_entry!(entry, tx_signature, expected_entry_pda: false, # as_of: Time, or :block_time (recovery)
                                        entry_token_pda: nil, vault: Solana::Vault.new, as_of: nil)
    derived_entry_pda = Solana::Keypair.encode_base58(
      vault.entry_pda(@contest.slug, current_user.web3_solana_address, entry.entry_number).first
    )
    raise "Entry PDA mismatch" if expected_entry_pda != false && expected_entry_pda != derived_entry_pda

    verify_solana_transaction!(
      tx_signature,
      instruction: entry_token_pda.present? ? "enter_contest_with_token" : "enter_contest",
      signer: current_user.web3_solana_address,
      writable: derived_entry_pda
    )

    as_of = Solana::TxVerifier.block_time(tx_signature, client: vault.client) if as_of == :block_time # verified above: the chain accepted it then
    entry.confirm_onchain!(tx_signature: tx_signature, entry_pda: derived_entry_pda, as_of: as_of)
    derived_entry_pda
  end

  # THE ONE CHOKE POINT FOR PER-CONTEST VISIBILITY, which is why the `pending`
  # filter lives here and not on twenty call sites.
  #
  # Every per-contest action routes through this before_action — #show and
  # #enter and #toggle_selection included, and #show skips authentication
  # entirely. A `pending` row is a contest whose create_contest broadcast has
  # not been verified: it may have no PDA at all, and Contests::PendingReconciler
  # may be about to delete it. Served unfiltered it renders as a real contest at
  # a guessable URL (the slug is derived from the name), offers a board to build
  # a lineup on, and sends any entry attempt at an address that holds nothing.
  #
  # ADMINS STILL SEE IT, deliberately — a stranded row is exactly what an
  # operator needs to open in order to repair it, and the reconciler's flagged
  # rows are resolved by hand. So this is a visibility rule, not an existence
  # rule: to everyone else a pending contest reads as not-found, which is what
  # it is until the chain says otherwise.
  def set_contest
    scope = admin? ? Contest.all : Contest.where.not(status: :pending)
    @contest = scope.find_by(slug: params[:id])
    return if @contest

    # Diagnostic — every "Contest not found" toast in the wild traces back
    # to this miss. Log enough forensics to identify the source: who, what
    # slug, what path, where they came from, browser vs Turbo, user-agent.
    # `grep '\[set_contest:miss\]' log/development.log` after the toast
    # appears to inspect.
    Rails.logger.warn(
      "[set_contest:miss] " \
      "slug=#{params[:id].inspect} " \
      "method=#{request.method} " \
      "path=#{request.fullpath.inspect} " \
      "referer=#{request.referer.inspect} " \
      "turbo_frame=#{request.headers['Turbo-Frame'].inspect} " \
      "xhr=#{request.xhr?} " \
      "format=#{request.format.to_s.inspect} " \
      "user=#{logged_in? ? current_user.id : 'guest'} " \
      "ua=#{request.user_agent.to_s.first(120).inspect}"
    )

    respond_to do |format|
      format.html { redirect_to contests_path, alert: "Contest not found" }
      format.json { render json: { error: "Contest not found" }, status: :not_found }
    end
  end

  # A retired-format contest has no live board (#live redirects it back here),
  # so it is never routed there, which also keeps the two redirects from looping.
  def route_to_live?
    @contest.turf_totals? && @contest.any_game_started?
  end

  def load_contest_page
    @creator = @contest.user
    @has_entry = logged_in? && @contest.entries.where(user: current_user, status: [:active, :complete]).exists?
    @seeds_data = load_seeds_data
    # Quest card mission (username -> newsletter -> invite). Only for entered
    # users — the card is gated on @has_entry, so current_user is present.
    @quest_step = current_user.quest_step if @has_entry

    # Current user's entries on this contest — preloaded once so the contest
    # header (dropdown) and the "Your Entries" navigation card on the show
    # page don't re-query. Includes complete entries so the card still works
    # in settled state for read-only reference.
    @my_active_entries = if logged_in?
                           current_user.entries
                                       .where(contest: @contest, status: [:active, :complete])
                                       .includes(selections: { slate_matchup: [:team, :game] })
                                       .order(:entry_number, :id)
                                       .to_a
                         else
                           []
                         end

    # Resolve params[:edit_entry] → an active entry owned by current_user on
    # this contest. Picked up by the show template to swap the leaderboard
    # for the selection board in edit mode.
    if logged_in? && params[:edit_entry].present? && @contest.open?
      @edit_entry = @my_active_entries.find { |e| e.slug == params[:edit_entry] && e.active? }
    end

    load_contest_board_data

    # "More Contests" selector at the bottom of the page.
    @other_contests = Contest.where(status: [:open]).ranked.where.not(id: @contest.id).includes(:slate)

    if @contest.onchain?
      begin
        @onchain_contest = Solana::Vault.new.read_contest(@contest.slug)
      rescue => e
        Rails.logger.warn "Failed to read onchain contest: #{e.message}"
      end
    end
  end

  def load_contest_board_data
    return load_final_standings if @contest.retired_format?

    if @contest.locked? || @contest.settled?
      cache_key = "contest/#{@contest.slug}/v#{@contest.updated_at.to_i}/show_data"
      cached = Rails.cache.fetch(cache_key, expires_in: 1.hour) do
        {
          matchups: @contest.matchups.ranked.includes(:team, :opponent_team, :game).to_a,
          entries: @contest.entries.where(status: [:active, :complete]).includes(:user, selections: { slate_matchup: [:team, :game] }).order(score: :desc).to_a
        }
      end
      @matchups = cached[:matchups]
      @entries = cached[:entries]
    else
      @matchups = @contest.matchups.ranked.includes(:team, :opponent_team, :game)
      @entries = @contest.entries.where(status: [:active, :complete]).includes(:user, selections: { slate_matchup: [:team, :game] }).order(score: :desc)
    end
    @cart_entry = @contest.entries.cart.find_by(user: current_user) if logged_in?
    @pending_recovery_ptx = find_pending_recovery_ptx
    @pending_payment = pending_payment_for_board
  end

  # What the board polls on load: the player's unresolved payment in this
  # contest, with the sentence it opens on. nil when there is none.
  def pending_payment_for_board
    entry = logged_in? && Entry.payment_in_flight_for(user: current_user, contest: @contest)
    return nil unless entry

    copy = unresolved_payment_copy(entry)
    { entry: entry.slug, error: copy[:error], code: copy[:code] == "pending" ? "entry_pending" : "entry_held" }
  end

  # Which game the live page opens on: whatever is being played, else whatever
  # is next, else the last one finished. Same order the strip is laid out in, so
  # the page opens on the chip at the far left rather than somewhere in the
  # middle of a row the reader has to go looking through.
  #
  # After first paint the choice belongs to the reader (Alpine `focus`, declared
  # outside every broadcast target so a score cannot reset it). This only picks
  # the starting one.
  def default_focus_game_slug(games)
    (games[:active].first || games[:upcoming].first || games[:completed].last)&.slug # completed is oldest-first; open on the latest final
  end

  # A retired-format contest has no slate and no board: its page reads the
  # entries' final rank, score and payout, which grading wrote on the rows.
  def load_final_standings
    @matchups = []
    @entries = @contest.entries.where(status: [:active, :complete]).includes(:user)
                       .order(Arel.sql("rank IS NULL"), :rank, score: :desc, id: :asc).to_a
  end

  # Stranded onchain entry from a refresh between sign-and-confirm. The
  # board JS reads this on init and POSTs /recover_pending_entry to either
  # auto-promote the entry (TX landed) or release it (TX failed). Returns
  # nil for guests, web2 users, off-chain contests, and the common case
  # where no PT is stranded.
  def find_pending_recovery_ptx
    return nil unless current_user&.web3_solana_address.present? && @contest.onchain?
    stranded = PendingTransaction.where(status: %w[pending submitted],
                                        initiator_address: current_user.web3_solana_address,
                                        target_type: "Entry")
                                 .where(target_id: @contest.entries.where(user_id: current_user.id).select(:id))

    # Recovery is ONLY for a PT that actually
    # BROADCAST (carries a tx_signature) — real money may have moved, so the
    # "Checking Your Last Entry" flow must resolve it. A signatureless PT
    # means nothing ever left the building (prepare_entry ran, confirm never
    # broadcast): no modal, no recovery — "if it fails, it fails". Quietly
    # retire the stale ones; the >10min guard leaves a tab that's mid-confirm
    # alone (confirm stamps the signature within seconds of broadcasting,
    # and it looks the PT up by the same pending/submitted scope).
    stranded.where(tx_signature: nil)
            .where(created_at: ..10.minutes.ago)
            .update_all(status: "expired", updated_at: Time.current)

    stranded.where.not(tx_signature: nil).order(created_at: :desc).first
  end

  # Pre-rendered seeds payload used by the contest show page's slate
  # progress card. Cache-first (the navbar preload no longer blocks on the
  # seeds RPC — see ApplicationController): returns the warm cached payload
  # when available, otherwise a zero payload so the card still renders and
  # the seeds_bar self-heals from `seedsNavbar` localStorage + the
  # 'navbar-seeds-update' event that refreshBalance() fires on load. Returns
  # nil for guests / non-wallet users so the view's `<% if @seeds_data %>`
  # gate keeps the card hidden.
  def load_seeds_data
    return unless logged_in? && current_user.solana_connected?
    display_seeds_data || seeds_payload(0)
  end

  def contest_params
    params.require(:contest).permit(:name, :slug, :slate_id, :contest_type, :season_id, :starts_at, :contest_image, :coming_soon, :locks_at_date_selected, :locks_at_time_selected, :locks_at_timezone_selected)
  end

  # Slates an operator may build a contest on. Weekly NFL slates carry a `week`
  # but no starts_at (the projections feed has no kickoff times), so they'd been
  # invisible to this form entirely — include them and order them by week after
  # the dated slates. #create refuses a contest whose lock time can't be
  # resolved, so a slate with no game times still can't produce a lock_timestamp
  # of 0 on-chain.
  def contest_slate_options
    Slate.where.not(name: "Default")
         .where("starts_at IS NOT NULL OR week IS NOT NULL")
         .order(Arel.sql("starts_at ASC NULLS LAST"), :week)
  end

  def default_start_for_slate(slate)
    slate&.default_contest_lock_at # the default LOCK (Contest::LockRule): NFL opening Sunday 11:00 Denver, else first kickoff
  end

  # Best-effort sport derivation from a slate's name. Slate/Team don't carry
  # a sport column in this app yet; matching the name string is sufficient
  # since slate names are operator-controlled and consistent.
  #   "World Cup 2026 Group 1" → "fifa"
  #   "NFL 2026 Week 1"        → "nfl"
  # Delegates to Slate#sport, which is the single home for this rule — the
  # selector row needs the same classification to pick its 🏈 / ⚽ marker, and
  # two copies of the regex would drift.
  def sport_for_slate(slate)
    slate&.sport || "fifa"
  end

  # :contest_image is intentionally NOT permitted here — the banner saves through
  # its own #update_banner action. Permitting it would let any future field on
  # the edit form submit an empty value and purge the existing attachment.
  def contest_update_params
    params.require(:contest).permit(:name, :tagline, :rank, :starts_at, :locks_at_date_selected, :locks_at_time_selected, :locks_at_timezone_selected, :chat_enabled, :coming_soon, :coming_soon_hold, :reveal_at_local)
  end

  # Would this edit MOVE the lock? Asked of an ASSIGNED, not-yet-saved contest,
  # because #update has to refuse before the write rather than after it —
  # `saved_change_to_starts_at?` can only answer once the row has already moved.
  #
  # COMPARED IN WHOLE SECONDS — the granularity the chain stores, since
  # set_contest_lock_time takes an i64 of them. Any difference above that is a
  # real move and is refused.
  #
  # THIS IS A BACKSTOP, NOT THE MECHANISM, and an earlier version of this
  # comment got that wrong in a way that hid a bug. It claimed the whole-second
  # compare also absorbed the edit form's minute-granular picker. It does not:
  # the contestLockPicker factory (shared/_alpine_factories) has a sync() that
  # writes `toISOString().substring(0, 16)`, which DROPS SECONDS, and an init()
  # that writes it on page load with no operator input. So
  # a contest locked at 12:34:56 by confirm_lock_time or the QA driver
  # resubmitted 12:34:00 — 56 seconds off — and a pure rename was refused as a
  # lock move. The fix is at the source: contests/edit.html.erb no longer emits
  # contest[starts_at] for an on-chain contest at all, so the form cannot
  # express a lock move on one. Loosening this compare to whole minutes was the
  # tempting alternative and is the wrong trade — it would hand back 59 seconds
  # of lock movement that nobody's Phantom ever signed.
  def lock_time_moved?(contest)
    return false unless contest.will_save_change_to_starts_at?

    contest.starts_at_was&.to_i != contest.starts_at&.to_i
  end

  # Unix seconds for the lock the client asked for: the ABSOLUTE value when it
  # named one, else the clamped RELATIVE offset the quick buttons send.
  #
  # `present?`, not `key?` — and in Ruby integer 0 IS present, so a deliberate
  # "clear the lock" survives the check while an absent param falls through to
  # the relative branch instead of silently reading as a clear.
  def requested_lock_timestamp
    return (Time.current + params[:in_seconds].to_i.clamp(0, 3600).seconds).to_i unless
      params[:lock_timestamp].present?

    ts = params[:lock_timestamp].to_i
    raise "Lock timestamp can't be negative" if ts.negative?

    ts
  end

  # POST /enter with no cart: the duplicate of a hold that already confirmed,
  # or a cart cleared elsewhere. JSON is answered 409 with the reason, never a
  # redirect (the board cannot parse one). The player's most recent row in the
  # contest says which.
  def render_no_cart_to_enter
    return redirect_to(contests_path, alert: "No cart entry found") unless request.format.json?

    latest = @contest.entries.where(user: current_user).order(updated_at: :desc, id: :desc).first
    return render_first_payment_landed(latest, as_success: false) if latest&.active? || latest&.complete?

    render json: { success: false, code: "no_cart", error: "There are no picks to enter. Add your picks and try again." },
           status: :conflict
  end

  # Clear Picks found the cart no longer a draft: it is kept. Confirmed means
  # the player is in; anything else is a payment still unresolved.
  def render_cart_kept(entry)
    return render_first_payment_landed(entry, as_success: false) if entry.active? || entry.complete?

    render_entry_payment_pending(entry, status: :conflict)
  end

  # #finalize's write-ahead stamp, run just before the bytes leave. It raises,
  # and so nothing is sent, when the row is no longer there to stamp.
  #
  # WHY A LOCK AND NOT A BARE `update!`. `update!` on a record whose row has
  # been deleted is an UPDATE that matches nothing, and ActiveRecord does not
  # raise on that: the stamp "succeeded" and the creator's prize pool was sent
  # for a contest with no row. Contests::PendingReconciler deletes a pending
  # row with no signature once it is ten minutes old, so a finalize stalled
  # that long between its save and this line could meet exactly that. The
  # reviewers judged it out of practical reach; it is closed here because the
  # cost is one row lock.
  #
  # `with_lock` reads the row again FOR UPDATE and raises RecordNotFound when
  # it is gone. The reconciler's delete takes the same lock and re-checks the
  # signature under it, so the two cannot cross: this stamp lands first and
  # the delete sees it, or the delete lands first and this raises.
  #
  # At the foot of the class so docs/workflows' line citations above hold.
  def stamp_create_signature!(contest, signature)
    contest.with_lock { contest.update!(onchain_tx_signature: signature) }
  rescue ActiveRecord::RecordNotFound
    raise "This contest request expired before it was sent, so nothing was sent and no funds moved. " \
          "Start the contest again."
  end

  # OPSEC-048: FrozenAccountGuard refuses a frozen account every write but this.
  # At the foot of the class so docs/workflows' line citations above hold.
  allow_frozen_account_writes only: :discard_prepared_entry, reason: "drops an unsigned prepared entry; it can only undo, never enter"
end

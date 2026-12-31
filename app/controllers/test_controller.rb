# Test-only endpoints used by Playwright specs, plus ONE operator-facing page
# (#quest_walk). Most of the routes are guarded in config/routes.rb with
# `unless Rails.env.production?`, so this controller is reachable in dev
# (Playwright boots against the dev server) and unreachable in production.
#
# EVERY ACTION IS REFUSED AT THE REQUEST outside test and development
# (#require_test_or_development, one before_action). `unless production?`
# admits every other RAILS_ENV, a staging or review-app dyno included. The
# walkthrough pair is narrower at the route too; see the gate note above
# QUEST_WALK_RUNGS, and #grant_web3_wallet for the same warning.
class TestController < ApplicationController
  # Namespaced so #set_pending_signatures only ever clears its own rows.
  E2E_SIGNATURE_TX_TYPE = "e2e_signature_probe".freeze

  skip_before_action :require_authentication
  skip_before_action :verify_authenticity_token

  # THE ONE REQUEST GUARD, FOR EVERY ACTION IN THIS FILE. No `only:` and no
  # `except:`, and it is prepended so it runs before anything the application
  # controller does: an action added below is guarded by being here.
  #
  # Most routes to this controller are drawn `unless Rails.env.production?`.
  # That admits every other RAILS_ENV, a staging or review-app dyno included,
  # and these actions take no sign-in while they reseed the database, seat
  # wallets, mint links and replace the chain client. A route is drawn once at
  # boot; this is where a request can actually be refused.
  #
  # It replaces the same check written into twelve of the actions and missing
  # from the rest (reseed, seed_contests, set_username and the others relied
  # on the route alone). test/controllers/test_controller_env_guard_test.rb
  # asks every drawn route.
  prepend_before_action :require_test_or_development

  # Fast inter-spec reset. Playwright spec files call this in test.beforeAll
  # to drop the most common cross-spec pollution sources without re-running
  # the full e2e/seed.rb. Specifically:
  #
  #   - rack-attack throttle counters: a previous spec's repeated logins
  #     push `login/email` over its 5/min limit; the next spec's
  #     loginAdmin then hangs at form-submit and times out.
  #   - Entry-token Rails.cache (entry_tokens/v1/...): a stale post-mint
  #     cache lingers ~60s and the next spec reads "0 available" even
  #     after the chain shows a token.
  #   - OmniAuth.config.mock_auth: stale provider hashes from
  #     set_oauth_mock leak into the next spec and sign in the wrong user.
  #
  # Returns counts so flake hunts can grep the spec output.
  def reseed
    cleared = []

    # UNDO #set_signing_csp: the switch is process-wide, so it lasts one spec file.
    Rails.configuration.x.signing_csp_enforced = SIGNING_CSP_ENFORCED_AT_BOOT

    # UNDO #stage_operator_chain: the staged chain is process-wide too.
    cleared << "operator_chain" if self.class.unstage_operator_chain!

    # UNDO #warm_entry_tokens' cache-store swap. That endpoint replaces the test
    # env's :null_store with a live MemoryStore so a cache-first page can render,
    # and the swap is PROCESS-WIDE and permanent — the e2e lane runs one shared
    # server with workers:1, so every spec file ordered after the warming one
    # would otherwise run against a live cache the test env never intended
    # (the site identity 1h, board data 1h, VAULT_STATE 1m, seasons 60s, Cdp::Catalog
    # 12h all persist across specs). That is an order-dependent flake, and the
    # kind that reads as "spec 40 is flaky" rather than "spec 4 changed the
    # world". reseed already runs in beforeEach across the lane, so restoring the
    # configured store here bounds the swap to the file that asked for it.
    configured = Rails.application.config.cache_store
    unless Rails.cache.class == ActiveSupport::Cache.lookup_store(configured).class
      Rails.cache = ActiveSupport::Cache.lookup_store(configured)
      cleared << "cache_store_restored"
    end

    # Rails.cache.delete_matched under the Redis cache store returns the
    # underlying Redis client array (circular ref) — don't render its return
    # value or to_json recurses to SystemStackError. We discard the return
    # and just note that we ran the call.
    #
    # rack-attack writes throttle counters under `rack::attack:<epoch>:<name>:<discriminator>`
    # (DOUBLE colon) — NOT `rack-attack:*`. Get the pattern wrong and the
    # counters survive the reseed and the next spec's login times out.
    begin
      Rails.cache.delete_matched("rack::attack:*")
      cleared << "rack::attack"
    rescue => e
      Rails.logger.warn "[reseed] delete_matched rack::attack:* failed: #{e.message}"
    end

    begin
      Rails.cache.delete_matched("entry_tokens/v1/*")
      cleared << "entry_tokens"
    rescue => e
      Rails.logger.warn "[reseed] delete_matched entry_tokens/v1/* failed: #{e.message}"
    end

    if defined?(OmniAuth) && OmniAuth.config.respond_to?(:mock_auth)
      OmniAuth.config.mock_auth.clear
      # Restore the real Google redirect for interactive dev between runs;
      # set_oauth_mock re-enables test_mode right before it's needed.
      OmniAuth.config.test_mode = false
      cleared << "omniauth_mocks"
    end

    # Wipe non-core users (id > 5) that linger from prior signup-flow tests.
    # Without this, referrals.spec.js's second run finds the existing
    # Phantom/Google/email-signup user with invited_by_id already set;
    # set_inviter doesn't re-fire; inviter counters stay at 0; assertions
    # fail. Core users (alex/mcritchie/mason/mack/turf at IDs 1-5 — human is
    # `alex`, bot is `mcritchie` after the 2026-09-04 swap, which reversed the
    # 2026-06-02 flip) stay — specs depend on their slugs being stable.
    #
    # destroy_all (not delete_all) so dependent: :destroy on User cascades
    # to entries, transaction_logs, stripe_purchases.
    begin
      victims = User.where("id > ?", 5)
      count = victims.count
      if count > 0
        victims.destroy_all
        cleared << "non_core_users(#{count})"
      end
    rescue => e
      Rails.logger.warn "[reseed] non-core user cleanup failed: #{e.class}: #{e.message[0,160]}"
    end

    # Agent API keys minted by a prior spec. The core users are never wiped, so
    # a key made for the seeded admin would otherwise still be listed — and
    # still count toward ApiKey::MAX_ACTIVE_PER_USER — in every later spec.
    begin
      api_key_count = ApiKey.delete_all
      cleared << "api_keys(#{api_key_count})" if api_key_count > 0
    rescue => e
      Rails.logger.warn "[reseed] api key cleanup failed: #{e.class}: #{e.message[0,160]}"
    end

    # Wipe core users' entries too — a spec that logs in as a core user and
    # enters a contest would otherwise meet a prior run's entry and be refused
    # as a duplicate. Same shape as the non-core cleanup but for entries the
    # user-cascade can't reach. FK order: selections → entries.
    begin
      selection_count     = Selection.delete_all
      entry_count         = Entry.delete_all
      cleared << "core_entries(#{entry_count})" if entry_count > 0
    rescue => e
      Rails.logger.warn "[reseed] entry cleanup failed: #{e.class}: #{e.message[0,160]}"
    end

    # Reset the geo row to its seeded default (geo-blocking OFF, the configured
    # default blocklist). `enabled` is a DB column (NOT session-scoped),
    # so a prior spec that flips geo-blocking on — geo.spec.js "blocked state",
    # geo_hold_validation.spec.js, or a retry that fails before its cleanup —
    # leaves blocking ENABLED for every later spec. With blocking on, the
    # admin/geo "Simulate WA" → "Simulating WA" flow renders/redirects
    # differently and times out (the documented geo.spec.js full-suite flake).
    # Specs that need blocking re-enable it themselves after reseed.
    begin
      geo = Studio::GeoSetting.current
      geo.enabled = false
      geo.banned_subdivisions = Studio.geo_default_banned_subdivisions
      geo.save!
      cleared << "geo_setting"
    rescue => e
      Rails.logger.warn "[reseed] geo_setting reset failed: #{e.class}: #{e.message[0,160]}"
    end

    render json: { ok: true, cleared: cleared }
  end

  # Phantom-mock admin handoff. The Playwright Phantom mock signs with
  # MOCK_PUBKEY_B58 (e2e/phantom-mock.js: 6ASf5EcmmEHTgDJ4X4ZT5vT6iHVJBXPg5AN5YoTCpGWt);
  # the canonical alex user's wallet is the operator's real Phantom
  # (7ZDJp7FU…) so manual browser auth resolves to alex. To keep both
  # flows working from the same dev DB:
  #
  #   - `use_phantom_mock_admin` — called from Playwright globalSetup.
  #     Stashes the human operator's current wallet into a Rails.cache key,
  #     then points them at MOCK_PUBKEY so loginViaPhantom resolves to the
  #     human admin. It resolves the human by EMAIL — see HUMAN_ADMIN_EMAIL for
  #     why that is not the username.
  #   - `restore_canonical_admin` — called from Playwright globalTeardown.
  #     Reads the stashed wallet back. If the cache key is missing
  #     (crash, container restart, expired), falls back to
  #     ENV["ADMIN_CANONICAL_WALLET"] or the hard-coded operator wallet.
  PHANTOM_MOCK_WALLET      = "6ASf5EcmmEHTgDJ4X4ZT5vT6iHVJBXPg5AN5YoTCpGWt".freeze
  ADMIN_WALLET_STASH_KEY   = "test/canonical_admin_wallet".freeze
  CANONICAL_ADMIN_FALLBACK = "7ZDJp7FUHhuceAqcW9CHe81hCiaMTjgWAXfprBM59Tcr".freeze

  # THE HUMAN OPERATOR, KEYED BY EMAIL — because the username churns and the
  # email does not; the username has traded places with the shared team
  # account's before.
  #
  # A stale username here does NOT fail as a missing user, which is what makes it
  # worth keying off: it finds the OTHER seeded admin, tries to hand it the mock
  # wallet the human already holds, and dies `Web3 solana address has already been
  # taken` (422) inside Playwright's globalSetup — so EVERY shard fails before
  # running a single test, reading as a wallet bug rather than a rename. Measured
  # 2026-09-04.
  HUMAN_ADMIN_EMAIL = "alex@mcritchie.studio".freeze

  def use_phantom_mock_admin
    human = User.find_by!(email: HUMAN_ADMIN_EMAIL)
    Rails.cache.write(ADMIN_WALLET_STASH_KEY, human.web3_solana_address, expires_in: 1.hour)
    # The mock wallet is not the roster's, so the fixture proves its mailbox too:
    # unproven, the row is refused a magic link (User#accept_mailbox_proof!).
    human.update!(web3_solana_address: PHANTOM_MOCK_WALLET, email_verified_at: human.email_verified_at || Time.current)
    render json: { ok: true, from: Rails.cache.read(ADMIN_WALLET_STASH_KEY), to: PHANTOM_MOCK_WALLET }
  end

  def restore_canonical_admin
    human = User.find_by!(email: HUMAN_ADMIN_EMAIL)
    stashed = Rails.cache.read(ADMIN_WALLET_STASH_KEY)
    Rails.cache.delete(ADMIN_WALLET_STASH_KEY)
    canonical = stashed.presence ||
      ENV["ADMIN_CANONICAL_WALLET"].presence ||
      CANONICAL_ADMIN_FALLBACK
    human.update!(web3_solana_address: canonical)
    render json: { ok: true, to: canonical, source: (stashed ? "stash" : "fallback") }
  end

  # Set the OmniAuth mock_auth payload for the next /auth/:provider call.
  # Playwright posts to this immediately before navigating to /auth/google_oauth2
  # so the e2e spec controls who "signs in" with Google.
  def set_oauth_mock
    provider = params[:provider].presence || "google_oauth2"
    # Opt into test_mode on demand so /auth/:provider short-circuits to the
    # callback with this mock instead of redirecting to Google. Development
    # keeps test_mode OFF by default (real Google flow); this turns it on for
    # the duration of a Playwright run, and reseed flips it back off.
    OmniAuth.config.test_mode = true
    OmniAuth.config.mock_auth[provider.to_sym] = OmniAuth::AuthHash.new(
      provider: provider,
      uid:      params[:uid].to_s,
      info: {
        email: params[:email].to_s,
        name:  params[:name].to_s
      }
    )
    render json: { ok: true }
  end

  # Force a user's referral cache counters to a specific value so the
  # Playwright account-UI tests can exercise the "1 of 2 friends" and
  # "ENTRY TOKEN COMING SOON" states without staging full signup flows.
  def set_user_referral_counts
    user = User.find_by!(slug: params[:slug])
    user.update_columns(
      invitees_count:            params[:invitees_count].to_i,
      invitees_in_contest_count: params[:invitees_in_contest_count].to_i
    )
    render json: { ok: true, user: user.slug,
                   ic:  user.invitees_count,
                   iic: user.invitees_in_contest_count }
  end

  # Create an :active Entry for the current session's user in a given
  # contest. Triggers Entry#after_commit → ReferralProgress.mark_entered!
  # naturally — same callback path the real /enter action would hit, but
  # without the on-chain Vault dance that needs devnet connectivity.
  # Returns the user's + inviter's slugs so the spec can verify state.
  def create_active_entry
    return render json: { error: "not logged in" }, status: :unauthorized unless current_user

    contest = Contest.find_by!(slug: params[:contest_slug])
    entry = Entry.create!(user: current_user, contest: contest, status: :active)
    # `picks: n` also picks the first n teams on the slate, so the entry's
    # leaderboard row has pills to lay out.
    picks = params[:picks].to_i.clamp(0, contest.picks_required)
    contest.matchups.to_a.uniq(&:team_slug).first(picks).each { |matchup| entry.selections.create!(slate_matchup: matchup) }

    render json: {
      ok: true,
      user_slug:    current_user.slug,
      inviter_slug: current_user.inviter&.slug
    }
  end

  # ── /contests featured-rail fixtures ──────────────────────────────────
  #
  # The rail's two browser-only properties — the right-edge fade appearing only
  # while something is off-screen, and the open-before-coming-soon order — both
  # need MORE THAN ONE contest to be observable, and the dev seed ships exactly
  # one. So the spec states its own premise here rather than inheriting a
  # fixture it cannot see.
  #
  # Every row is slugged with one prefix and the spec deletes them by that
  # prefix when it finishes, so this cannot leave the rail wider than it found
  # it. That matters more than it sounds: the lane runs `workers: 1` against
  # ONE database, and a leftover contest is paid for by every later spec that
  # measures this page.
  #
  # `skip_onchain_callback` is not optional. Contest's after_create mints a
  # Contest PDA on devnet unless the flag is set, and Rails.env.test? — which
  # skips it automatically — is FALSE here: Playwright boots the app in
  # DEVELOPMENT. Without the flag each of these would make a real RPC round
  # trip and the seeding call would hang or fail.
  #
  # `onchain: true` also gives each row a Contest PDA address (made up, never
  # created on chain), so /proof-of-reserves lists it; its spec stages the
  # server's chain read with #stage_reserves.
  E2E_RAIL_SLUG_PREFIX = "e2e-rail-".freeze

  def seed_contests
    count = params[:count].to_i.clamp(1, 12)
    onchain = ActiveModel::Type::Boolean.new.cast(params[:onchain])
    # `upcoming: true` locks them a week out on the e2e contest's own slate,
    # whose games have not started, so their pages show the board rather than
    # redirect to the live page.
    upcoming = ActiveModel::Type::Boolean.new.cast(params[:upcoming])
    slate = (Contest.find_by(slug: "world-cup-2026")&.slate if upcoming) || Slate.order(:id).first
    return render json: { error: "no slate to hang a contest on" }, status: :unprocessable_entity if slate.nil?

    made = (1..count).map do |i|
      Contest.new(
        # ONE deliberately long name in the set. The rail's cards are a fixed
        # width and their titles are pinned to a single line; a fixture of
        # uniformly short names makes that measurement pass whether the rule is
        # applied or not.
        name: i == 1 ? "E2E Rail Contest With A Deliberately Very Long Operator Typed Name" : "E2E Rail Contest #{i}",
        slug: "#{E2E_RAIL_SLUG_PREFIX}#{i}",
        status: "open",
        coming_soon: false,
        entry_fee_cents: 1900,
        max_entries: 29,
        contest_type: "standard",
        slate: slate,
        starts_at: (1.week.from_now if upcoming),
        # Newest first inside the rail's open band, so the spec can name the
        # order it expects rather than discover it.
        created_at: i.minutes.ago,
        onchain_contest_id: (Solana::Keypair.encode_base58(Digest::SHA256.digest("#{E2E_RAIL_SLUG_PREFIX}#{i}")) if onchain)
      ).tap { |c| c.skip_onchain_callback = true }.tap(&:save!)
    end

    render json: { ok: true, slugs: made.map(&:slug) }
  end

  # Seed / clear treasury signature requests for the Signatures-badge spec.
  #
  # The badge's whole point is the difference between "pending" and "actually
  # waiting on you", so the spec has to be able to create BOTH kinds — a stale
  # row that must not be counted, and a live one that must. Without this it
  # could only ever observe whatever the seed happened to leave behind, which
  # in practice is zero, and the bold branch (the one that matters) would never
  # be exercised at all.
  def set_pending_signatures
    PendingTransaction.where(tx_type: E2E_SIGNATURE_TX_TYPE).delete_all

    live = params[:live].to_i
    stale = params[:stale].to_i
    (live + stale).times do |i|
      PendingTransaction.create!(
        tx_type: E2E_SIGNATURE_TX_TYPE,
        serialized_tx: "E2E_WIRE_#{i}",
        status: "pending",
        stale: i >= live,
        initiator_address: "e2e",
        metadata: {}.to_json
      )
    end

    render json: { ok: true, live: live, stale: stale,
                   awaiting: PendingTransaction.awaiting_signature.count }
  end

  # THE TREASURY PAGE WITH A THIRD-SIGNATURE ROW — a host
  # harness for e2e/treasury_cosign_row_layout.spec.js.
  #
  # WHY A HARNESS. The controls that overflowed a phone — the second-wallet
  # select and the signing roster — render only when a row's
  # `extra_cosigners_needed` is positive, and no seedable row has a cosignable
  # type (the wall e2e/cosign_two_wallet_signatures.spec.js documents). Overflow is a
  # layout fact only a real browser can measure, so this renders the REAL
  # admin/pending_transactions/index template, in the real layout, against the
  # real stylesheet, and stubs exactly TWO answers per row: how many signatures
  # the action needs and how many extra wallets that leaves. Every element the
  # spec measures is the page's own markup — no copied fixture that could drift.
  #
  # UNSAVED ROWS, ON PURPOSE. Nothing here writes the database, so the
  # treasury's EMPTY state (e2e/audit.spec.js) cannot be polluted by this spec.
  #
  # The index resolves its roster partial by a RELATIVE name, which looks in the
  # rendering controller's view prefixes — so the admin prefix is put first, the
  # way Admin::PendingTransactionsController would resolve it.
  def treasury_layout_harness
    lookup_context.prefixes = ["admin/pending_transactions", *lookup_context.prefixes]

    contest = Contest.new(name: "NFL 2026 Week 2 Main Slate")
    rows = [
      { slug: "ptx-9001", tx_type: "settle_contest", target: contest,
        metadata: { settlements: [{ payout: 12_500_000 }, { payout: 7_500_000 }] } },
      { slug: "ptx-9002", tx_type: "sweep_operator_revenue",
        metadata: { currency_mint: "4zMMC9srt5Ri5X14GAgXhaHii3GnPAEERYPJgZJDncDU", amount: 0 } },
      { slug: "ptx-9003", tx_type: "cancel_contest", target: contest, status: "submitted",
        cosigner_address: Solana::Config::MULTISIG_COSIGNER,
        tx_signature: "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW",
        metadata: { creator: "9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin" } }
    ]

    @pending = rows.map do |attrs|
      tx = PendingTransaction.new({ status: "pending", serialized_tx: "HARNESS_WIRE", created_at: 3.minutes.ago }
                                    .merge(attrs, metadata: attrs[:metadata].to_json))
      tx.define_singleton_method(:required_signatures) { 3 }
      tx.define_singleton_method(:extra_cosigners_needed) { 1 }
      tx
    end
    @pending_count    = @pending.count(&:pending?)
    @primary_cosigner = Solana::Config::MULTISIG_COSIGNER
    @eligible_extras  = Solana::CosignPlan.eligible_cosigners - [@primary_cosigner]
    # The platform cosigner as this lane holds it: absent, so every row keeps
    # the two-wallet controls this harness measures.
    @platform         = Solana::PlatformCosigner.current
    @platform_extras  = nil
    @fee_payer        = { address: Solana::CosignPlan.admin_address, balance_sol: 6.2313, funded: true }

    render "admin/pending_transactions/index"
  end

  def clear_seeded_contests
    removed = Contest.where("slug LIKE ?", "#{E2E_RAIL_SLUG_PREFIX}%").destroy_all.map(&:slug)
    render json: { ok: true, removed: removed }
  end

  # Stage what /proof-of-reserves' SERVER read finds on chain. The e2e stack's
  # RPC is a dead loopback and the seeded contests' accounts were never
  # created, so this runs the real Solana::ReserveReader against a chain that
  # answers account bytes (`chain: funded`, every pool holding its prize),
  # answers that no account exists (`chain: absent`), or refuses the
  # connection (`chain: down`), and leaves the reader's own cache
  # entry behind. The page then decodes, caches and renders by its real path.
  #
  # It installs a live cache store, as #warm_entry_tokens does and for the same
  # reason; #reseed restores the configured one.
  def stage_reserves
    require Rails.root.join("test/support/reserve_fixtures").to_s
    Rails.cache = ActiveSupport::Cache::MemoryStore.new if Rails.cache.is_a?(ActiveSupport::Cache::NullStore)

    vault = Solana::Vault.new
    targets = Contest.listed.where.not(onchain_contest_id: nil).map do |contest|
      Solana::ReserveReader::Target.new(
        slug: contest.slug, contest_pda: contest.onchain_contest_id,
        prize_pool_pda: Solana::Keypair.encode_base58(vault.prize_pool_pda(contest.slug).first)
      )
    end
    client = if params[:chain] == "down"
      ReserveFixtures::Client.new(raises: Errno::ECONNREFUSED.new)
    elsif params[:chain] == "absent"
      # The provider answers, and says none of the accounts exists: what a
      # read of the wrong cluster looks like.
      ReserveFixtures::Client.new({})
    else
      ReserveFixtures::Client.new(targets.flat_map do |t|
        [[t.contest_pda, ReserveFixtures.contest_account(slug: t.slug)], [t.prize_pool_pda, ReserveFixtures.pool_account(150_000_000)]]
      end.to_h)
    end

    Rails.cache.delete(Solana::ReserveReader.cache_key(targets))
    snapshot = Solana::ReserveReader.new(client: client).snapshot(targets)
    render json: { ok: true, status: snapshot.status, contests: targets.size, provider_calls: client.calls.length,
                   store: Rails.cache.class.name }
  end

  # ── THE OPERATOR'S VAULT PAGES, ON A STAGED CHAIN ─────────────────────────
  #
  # e2e/admin_vault_server_broadcast.spec.js drives /admin/vault_state and
  # /admin/vault_init for real: the real pages, the real build, relay, status
  # and confirm actions, the real Solana::OperatorRelay. Only the chain is
  # staged, because the e2e stack's RPC is a dead loopback:
  #
  #   * `Solana::Config.client` answers a RelayStubClient (test/support), so a
  #     "send" is recorded and goes nowhere;
  #   * `Solana::Vault#read_vault_state` answers the staged VaultState
  #     (`vault`: active | paused | uninitialized), seating the spec's wallets;
  #   * the spec's wallets join `Solana::Config::MULTISIG_SIGNERS`, which the
  #     build actions check a cosigner against.
  #
  # NO REAL KEY AND NO REAL CLUSTER. The server signs its slot with the
  # test-env key (Solana::Keypair::TEST_ADMIN_SEED) and the browser with keys
  # the spec derives from fixed seeds.
  #
  # `chain` says what the staged cluster answers from now on:
  #
  #   silent     takes the send; has no status for it yet (the default)
  #   confirmed  the status reads confirmed
  #   failed     the status reads an on-chain error (6046, InsufficientSigners)
  #   refuse     the simulation refuses the wire (6046)
  #   send_down  the send times out
  #   unread     the status read fails
  #   hang       every call takes the request and never answers (60 seconds):
  #              the relay's wall-clock budget is what ends each one
  #
  # Process-wide, like #stage_reserves: the lane runs one server and one
  # worker. #reseed removes it; so does `chain: off`.
  STAGED_CHAIN_ERR = { "InstructionError" => [2, { "Custom" => 6046 }] }.freeze

  module StagedOperatorClient
    def client(**options)
      TestController.staged_operator_chain&.fetch(:client) || super
    end
  end

  module StagedVaultState
    def read_vault_state(**options)
      staged = TestController.staged_operator_chain
      staged ? staged[:vault_state] : super
    end
  end

  class << self
    attr_accessor :staged_operator_chain

    def unstage_operator_chain!
      staged = staged_operator_chain
      return false unless staged

      staged[:seated].each { |key| Solana::Config::MULTISIG_SIGNERS.delete(key) }
      self.staged_operator_chain = nil
      true
    end
  end

  #
  # GUARDED AT THE REQUEST, like #grant_web3_wallet and its siblings: the
  # route is drawn `unless Rails.env.production?`, which admits a staging or
  # review-app dyno, and this action replaces the chain client and seats
  # wallets in the signer list for the whole process, with no sign-in.
  def stage_operator_chain
    require Rails.root.join("test/support/relay_stub_client").to_s
    self.class.unstage_operator_chain!
    return render json: { ok: true, staged: false } if params[:chain] == "off"

    Solana::Config.singleton_class.prepend(StagedOperatorClient) unless Solana::Config.singleton_class < StagedOperatorClient
    Solana::Vault.prepend(StagedVaultState) unless Solana::Vault < StagedVaultState

    wallets = params[:wallets].to_s.split(",").map(&:strip).reject(&:blank?)
    seated = wallets - Solana::Config::MULTISIG_SIGNERS
    Solana::Config::MULTISIG_SIGNERS.concat(seated)

    client = RelayStubClient.new
    case params[:chain].to_s
    when "confirmed" then client.status = RelayStubClient::CONFIRMED
    when "failed" then client.status = { "err" => STAGED_CHAIN_ERR, "confirmationStatus" => "confirmed" }
    when "refuse" then client.simulation = { "err" => STAGED_CHAIN_ERR, "logs" => [] }
    when "send_down" then client.send_answer = Solana::Client::RpcError.new("Net::ReadTimeout")
    when "unread" then client.status = Solana::Client::RpcError.new("HTTP 503")
    when "hang" then client.status = client.simulation = client.send_answer = RelayStubClient::Hang.new(60)
    end
    admin = Solana::Keypair.admin.to_base58
    signers = [admin, *wallets]
    vault_state =
      unless params[:vault] == "uninitialized"
        { pda: Solana::Keypair.encode_base58(Solana::Vault.new(client: client).vault_state_pda.first),
          signers: signers.first(3), signers_ext: signers.drop(3), signer_slots: signers, active_signers: signers,
          active_signer_count: signers.length, threshold: 2, paused: params[:vault] == "paused",
          usdc_mint: Solana::Config::USDC_MINT, usdt_mint: Solana::Config::USDT_MINT,
          treasury_authority: Solana::Config.squads_vault_pda, accepted_currencies: [], registered_currencies: [] }
      end

    self.class.staged_operator_chain = { client: client, vault_state: vault_state, seated: seated }
    render json: { ok: true, staged: true, admin: admin, vault: params[:vault].presence || "active", chain: params[:chain].presence || "silent" }
  end

  # What the staged chain was asked to do, for the spec to assert on: every
  # wire the SERVER sent, and how often it simulated and read a status.
  # #retune_operator_chain changes the staged answers and keeps this record.
  def operator_chain_calls
    staged = self.class.staged_operator_chain
    return render json: { staged: false } unless staged

    client = staged[:client]
    render json: { staged: true, sent: client.sent, simulated: client.count(:simulate_transaction),
                   status_reads: client.count(:confirm_transaction) }
  end

  # Change what the staged chain answers WITHOUT replacing it, so a spec can
  # watch one transaction go from unconfirmed to its final state.
  def retune_operator_chain
    staged = self.class.staged_operator_chain
    return render json: { error: "no staged chain" }, status: :unprocessable_entity unless staged

    client = staged[:client]
    case params[:chain].to_s
    when "confirmed" then client.status = RelayStubClient::CONFIRMED
    when "failed" then client.status = { "err" => STAGED_CHAIN_ERR, "confirmationStatus" => "confirmed" }
    when "unread" then client.status = Solana::Client::RpcError.new("HTTP 503")
    when "silent" then client.status = nil
    end
    render json: { ok: true, chain: params[:chain] }
  end

  # Give the signed-in user a managed (custodial) wallet — i.e. make them a
  # GRANDFATHERED web2 user.
  #
  # Why this exists: web3-only onboarding (AppFlags.web3_only_onboarding?) means
  # signup no longer mints a managed wallet, so a spec whose SUBJECT is the
  # managed-wallet path (quest_ladder_web2) can no longer get one as a side
  # effect of signing up. That audience still exists and is still supported —
  # so the spec now STATES its premise here instead of inheriting it.
  #
  # Mints its own keypair rather than calling User#generate_managed_wallet!,
  # which deliberately early-returns while the flag is on.

  # Put the signed-in user on one side of the entry age gate.
  #
  # e2e/seed.rb stamps every seeded user as age-verified so the dozen specs that
  # enter contests are not each stopped by a date-of-birth card. A spec whose
  # SUBJECT is what the gate withholds (e2e/agent_api_keys.spec.js: no key until
  # the gate is passed) has to state the opposite premise, and there is no way
  # back to "unverified" through the UI — verification is one-way by design.
  #
  # `verified: false` clears the stamp; anything else restores it. The spec then
  # passes the gate through the real birthday card, which is the behaviour under
  # test; this only arranges the starting state.
  def set_age_verified
    return render json: { error: "not logged in" }, status: :unauthorized unless current_user

    verified = params[:verified].to_s != "false"
    current_user.update_columns(
      age_attested_at: verified ? Time.current : nil,
      birth_year: (1990 if verified), birth_month: (1 if verified), birth_day: (1 if verified)
    )
    render json: { ok: true, slug: current_user.slug, age_verified: current_user.age_attested_at.present? }
  end

  # Gives the signed-in user a username, so a spec can render a real long name
  # in the navbar (e2e/navbar_polish.spec.js). Validated as a user's own change
  # is (3..30 characters, letters, digits, hyphen, underscore), so a spec can
  # only seed a name a real account could hold.
  def set_username
    return render json: { error: "not logged in" }, status: :unauthorized unless current_user

    if current_user.update(username: params[:username].to_s)
      render json: { ok: true, slug: current_user.slug, username: current_user.username }
    else
      render json: { ok: false, errors: current_user.errors.full_messages }, status: :unprocessable_entity
    end
  end

  def grant_managed_wallet
    return render json: { error: "not logged in" }, status: :unauthorized unless current_user

    if current_user.web2_solana_address.blank?
      keypair = Solana::Keypair.generate
      current_user.update!(web2_solana_address: keypair.to_base58,
                           encrypted_web2_solana_private_key: keypair.encrypt)
    end

    render json: { ok: true, slug: current_user.slug,
                   address: current_user.web2_solana_address,
                   wallet_kind: current_user.wallet_kind }
  end

  # Warm a user's entry-token cache so /admin/free_entries renders a REAL row
  # without a chain read.
  #
  # The page is deliberately cache-first: a cold row renders "syncing…" and
  # offers neither Mint nor Burn, which is correct behaviour and also means the
  # burn controls are unreachable in a browser unless something has warmed the
  # exact key the controller reads. Minting real tokens to warm it would put an
  # irreversible on-chain write in a PR lane; this writes the same cache entry
  # list_entry_tokens would have written, in the shape decode_entry_token
  # returns.
  #
  # `unconsumed` of the `minted` total stay spendable — that split is the whole
  # thing the burn controls key off.
  def warm_entry_tokens
    user = params[:slug].present? ? User.find_by(slug: params[:slug]) : current_user
    return render json: { error: "no user" }, status: :unprocessable_entity unless user

    address = user.solana_address
    return render json: { error: "user has no wallet" }, status: :unprocessable_entity if address.blank?

    minted     = params.fetch(:minted, 3).to_i
    unconsumed = params.fetch(:unconsumed, minted).to_i.clamp(0, minted)

    tokens = Array.new(minted) do |i|
      spent = i >= unconsumed
      { pda: "pda-e2e-#{i}", source_ref: "operator:e2e:#{i}", source: 0,
        consumed: spent, consumed_at: spent ? 1_700_000_000 : nil,
        burned: false, created_at: 1_700_000_000 + i }
    end

    # The e2e lane boots the server with RAILS_ENV=test (playwright.config.js
    # webServer, and bin/e2e-parallel), and config/environments/test.rb pins
    # :null_store — every write is a no-op and every read nil. A cache-first page
    # therefore renders "syncing…" forever there, and the free-entries row's
    # buttons are unreachable to any browser spec.
    #
    # Installing a real store HERE rather than in test.rb keeps this away from the
    # RAILS SUITE entirely: the route does not exist in production, minitest never
    # calls it, so `Rails.cache` stays a NullStore for every existing test — which
    # is what free_entries_render_no_rpc_test and the navbar tests rely on when
    # they inject their own MemoryStore.
    #
    # It is NOT free for the E2E LANE, and an earlier version of this comment
    # wrongly claimed it was ("blast radius at zero"). The swap is process-wide
    # and outlives the request: the lane runs ONE shared server with workers:1, so
    # every spec file ordered after the warming one would keep running against a
    # live cache. #reseed therefore restores the configured store, and it runs in
    # beforeEach across the lane — that restore is what actually bounds this, not
    # anything in these few lines.
    if Rails.cache.is_a?(ActiveSupport::Cache::NullStore)
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
    end

    Rails.cache.write(Solana::Vault.entry_tokens_cache_key(address), tokens, expires_in: 5.minutes)

    # Read back through the same accessor the page uses. A store that failed to
    # install would otherwise hand the spec a cheerful ok:true and then render an
    # empty row, sending the spec hunting for a bug in the view.
    # nil?, not blank?: minted=0 warms an EMPTY list, which is a real answer
    # (a brand-new user holds nothing) and is exactly what a Grant spec needs.
    warmed = Rails.cache.read(Solana::Vault.entry_tokens_cache_key(address))
    if warmed.nil?
      return render json: { error: "cache write did not stick (store: #{Rails.cache.class})" },
                    status: :unprocessable_entity
    end

    render json: { ok: true, slug: user.slug, address: address, store: Rails.cache.class.name,
                   minted: minted, unconsumed: unconsumed }
  end

  # Stage a user's quest ladder position so Playwright can land on a specific
  # quest_step / next_quest without driving the (on-chain) username + chat
  # quests first. The contest-card ladder + the gear "Next: …" pointer both read
  # User#quest_step / #next_quest, which derive from these timestamp columns:
  #   username_changed_at  → first_username_change?  (username quest done)
  #   first_chat_message_at → first_chat_message?    (chat quest done)
  #   joined_email_list_at  → subscribed_to_newsletter? (newsletter quest done)
  # Mirrors set_user_referral_counts: update_columns (no callbacks/validations),
  # current_user by default (slug optional). Only advances flags FORWARD — fresh
  # users already start with all three nil.
  def set_quest_state
    user = params[:slug].present? ? User.find_by(slug: params[:slug]) : current_user
    return render json: { error: "no user" }, status: :unprocessable_entity unless user

    truthy = ->(v) { v == true || v.to_s == "true" }
    cols = {}
    cols[:username_changed_at]    = Time.current if truthy.call(params[:username_changed])
    cols[:first_chat_message_at]  = Time.current if truthy.call(params[:chat_sent])
    if truthy.call(params[:subscribed])
      cols[:joined_email_list_at] = Time.current
      cols[:left_email_list_at]   = nil
    end
    user.update_columns(cols) if cols.any?

    render json: { ok: true, slug: user.slug,
                   quest_step: user.quest_step, next_quest: user.next_quest }
  end

  # Move ONE game's kickoff, so a browser spec can put a team card into its
  # locked ("Game Started") state — a state the seed never holds, because every
  # seeded span game is weeks ahead.
  #
  #   contest:    slug — uses the game behind its first pickable matchup, or
  #   game_slug:  a specific game (how a spec puts the kickoff BACK)
  #   kickoff_at: ISO8601; omitted means five minutes ago, i.e. "started"
  #
  # Answers with the PREVIOUS kickoff. #reseed does not rewrite games, so the
  # spec that starts a game owns restoring it; a started game left behind would
  # send every later spec's /contests/:slug visit to the live board.
  def set_game_kickoff
    matchup = nil
    game = if params[:game_slug].present?
             Game.find_by(slug: params[:game_slug])
    else
             matchup = Contest.find_by(slug: params[:contest])&.pickable_matchups&.find(&:game)
             matchup&.game
    end
    return render json: { error: "no game" }, status: :unprocessable_entity unless game

    previous = game.kickoff_at
    # A kickoff_at key that is PRESENT but blank restores a game that had none;
    # only an omitted key means "start it".
    kickoff = if params.key?(:kickoff_at) then params[:kickoff_at].presence && Time.iso8601(params[:kickoff_at])
    else 5.minutes.ago
    end
    game.update_columns(kickoff_at: kickoff)

    render json: { ok: true, game_slug: game.slug, matchup_id: matchup&.id, team: matchup&.team&.name,
                   previous_kickoff_at: previous&.iso8601, kickoff_at: game.kickoff_at&.iso8601 }
  end

  # Stage a WEB3 account for the step-up specs: an email-addressable user that
  # holds a self-custody wallet and a remembered brand.
  #
  # There is no way to reach this state through the UI in a headless browser —
  # a real self-custody link needs an extension to sign — and it is the exact
  # precondition the step-up card exists for (a wallet account arriving by magic
  # link). So the backdoor stages the ACCOUNT, and the spec still walks the real
  # magic-link round trip into it, which is where the behaviour under test lives.
  #
  # web3_solana_address is a synthetic base58 keypair, not a real wallet: the
  # specs assert the CARD, never a signature, so the address only has to be
  # well-formed and unique.
  #
  # SECURITY: this MINTS a verified, wallet-holding account for ANY email and
  # overwrites the wallet on an existing one — the same account-takeover shape
  # as magic_link_token below, so it carries the same hard-gate. The routes.rb
  # guard only blocks production; never let a staging / review-app dyno
  # (RAILS_ENV != production) serve it.
  def grant_web3_wallet
    email = params[:email].to_s.strip.downcase
    return render json: { error: "email required" }, status: :unprocessable_entity if email.blank?

    user = User.find_or_initialize_by(email: email)
    user.name ||= "Wallet Tester"
    user.save! if user.new_record?

    user.update_columns(
      web3_solana_address: Solana::Keypair.generate.to_base58,
      # Straight through the normalizer so a spec cannot stage a brand the app
      # itself would refuse to store.
      web3_wallet_provider: Solana::WalletProvider.normalize(params[:provider]),
      web3_authenticated_at: Time.current,
      email_verified_at: Time.current
    )

    render json: { ok: true, slug: user.slug, address: user.web3_solana_address,
                   provider: user.web3_wallet_provider, wallet_kind: user.wallet_kind }
  end

  # Mint a magic-link token for an email so Playwright can drive the
  # create-or-login consume flow without a real inbox. Mirrors what
  # MagicLinksController#create emails (contest + validated picks fold into the
  # signed return_to).
  #
  # SECURITY: this hands out a LIVE, consumable sign-in credential for ANY
  # email — an account-takeover primitive if exposed. The route guard only
  # blocks production, so we additionally hard-gate to test/development here:
  # never let a staging / review-app dyno (RAILS_ENV != production) serve it.
  def magic_link_token
    contest = Contest.find_by(slug: params[:contest].presence)
    # A spec may name where the link lands (the claim-mode confirmation), under
    # the same check the /signin card applies before forwarding one.
    return_to = contest ? contest_path(contest) : auth_return_to
    if contest && params[:picks].present?
      ids   = params[:picks].to_s.split(",").map(&:to_i).select(&:positive?).first(6)
      picks = ids & contest.matchups.where(id: ids).pluck(:id)
      return_to = "#{return_to}?picks=#{picks.join(',')}" if picks.present?
    end
    # age_attested: the e2e login backdoor models a user who checked the
    # legal-age box on the auth card (consume refuses NEW accounts without it).
    token = Studio::Link.create_magic_link(email: params[:email].to_s, return_to: return_to, age_attested: true).token
    render json: { ok: true, token: token, url: link_path(token: token) }
  end

  # Reveals the claim link for a gift a spec just sent through /admin/entry_gifts.
  #
  # READ-ONLY BY DESIGN — it creates no gift and mints no link. The spec drives
  # the real admin form for that, so what it claims is the link the real send
  # path produced; an endpoint that built its own would let the two drift and the
  # e2e would certify a fiction.
  def entry_gift_link
    gift = EntryGift.where(recipient_email: params[:email].to_s.strip.downcase)
                    .order(:created_at).last
    return render json: { ok: false, error: "no gift for that address" }, status: :not_found if gift.nil?
    return render json: { ok: false, error: "gift has no link" }, status: :not_found if gift.link.nil?

    # `wallet: "managed"` so this returns the URL the recipient ACTUALLY
    # receives. EntryGiftMailer#gift_invite mints the claim link with that
    # parameter, and a spec handed a bare /l/<token> would be exercising a URL
    # no gift email ever sends — silently skipping the nudge it is there to
    # prove.
    render json: { ok: true, token: gift.link.token,
                   url: link_path(token: gift.link.token, wallet: "managed"),
                   status: gift.status }
  end

  # Read-only JSON view of a user's referral state so specs can assert
  # without scraping HTML. Looks up by slug (path param).
  def user_info
    user = User.find_by!(slug: params[:slug])
    render json: {
      slug:                      user.slug,
      username:                  user.username,
      email:                     user.email,
      contest_entered:           user.contest_entered?,
      invitees_count:            user.invitees_count,
      invitees_in_contest_count: user.invitees_in_contest_count,
      inviter_slug:              user.inviter&.slug
    }
  end

  # ── THE QUEST WALKTHROUGH (development only) ──────────────────────────────
  #
  # A page that drives a REAL user up and down the quest ladder so the gear
  # sidebar's lead line can be seen in every state it has, without hand-editing
  # the database. GET renders it; POST parks the signed-in user on a rung and
  # stages a free-entry count, then redirects back.
  #
  # WHY IT IS HERE RATHER THAN A NEW CONTROLLER. Everything it needs already
  # lives in this file: #set_quest_state writes the same three timestamp columns,
  # #grant_managed_wallet mints the same keypair, and #warm_entry_tokens already
  # solved the one hard part (see the cache note below). What was missing was
  # never a capability — it was a surface a person can click. This is that
  # surface over the same backdoors, and it deliberately adds no new power.
  #
  # WHAT IT ADDS THAT #set_quest_state COULD NOT DO. That endpoint only ratchets
  # FORWARD: it writes timestamps and never clears them, which is right for a
  # spec that stages once and throws the user away, and useless to an operator
  # walking the ladder both ways in one session. QUEST_WALK_RUNGS states each
  # rung as the COMPLETE column set, so every move is absolute and idempotent —
  # :join is reachable from :invite, and clicking the same rung twice is a no-op
  # rather than a drift.
  #
  # ── THE GATE ──
  # TWO LAYERS, AND THE SECOND ONE IS THE LOAD-BEARING ONE.
  #
  #   1. config/routes.rb draws these two routes under
  #      `if Rails.env.development? || Rails.env.test?` — NOT under the
  #      `unless Rails.env.production?` block its siblings sit in. That block
  #      admits EVERY non-production RAILS_ENV, a staging or review-app dyno
  #      included, which #grant_web3_wallet already warns about in its own
  #      comment. These actions rewrite a real user's quest columns and mint a
  #      wallet key, so they get the narrower guard.
  #   2. #require_test_or_development repeats the same condition at REQUEST time.
  #
  # Layer 1 is invisible at runtime — a route that was not drawn leaves nothing
  # to assert on, and a mis-merge that moved these lines into the broader block
  # would be silent. Layer 2 is what QuestWalkGateTest actually pins: a request
  # arriving with RAILS_ENV=production, or any staging-shaped env, is refused
  # 403 by the controller whether or not the route exists. Deleting either layer
  # leaves the other standing.
  QUEST_WALK_RUNGS = {
    # The ladder is join -> username -> chat -> newsletter -> invite. A NIL
    # timestamp means that quest is still OPEN (User#first_username_change? and
    # friends test for nil), so each rung clears every column above it. Same
    # shape as GearSidebarStatusTest::QUEST_STATE, stated absolutely.
    "join" => { contest_entered: false, username_changed_at: nil,
                first_chat_message_at: nil, joined_email_list_at: nil, left_email_list_at: nil },
    "username" => { contest_entered: true, username_changed_at: nil,
                    first_chat_message_at: nil, joined_email_list_at: nil, left_email_list_at: nil },
    "chat" => { contest_entered: true, username_changed_at: :now,
                first_chat_message_at: nil, joined_email_list_at: nil, left_email_list_at: nil },
    "newsletter" => { contest_entered: true, username_changed_at: :now,
                      first_chat_message_at: :now, joined_email_list_at: nil, left_email_list_at: nil },
    "invite" => { contest_entered: true, username_changed_at: :now,
                  first_chat_message_at: :now, joined_email_list_at: :now, left_email_list_at: nil }
  }.freeze

  def quest_walk
    @walk_user   = current_user
    @walk_wallet = current_user ? entry_token_wallet_address : nil
    @walk_store  = Rails.cache.class.name
  end

  def set_quest_walk
    return redirect_to quest_walk_path unless current_user

    if (rung = QUEST_WALK_RUNGS[params[:rung].to_s])
      # update_columns: no callbacks, no validations — Entry's after_commit
      # ratchet is what normally sets contest_entered, and it is one-way.
      current_user.update_columns(rung.transform_values { |v| v == :now ? Time.current : v })
    end

    stage_walk_free_entries(params[:free_entries].to_i.clamp(0, 9)) if params[:free_entries].present?

    redirect_to quest_walk_path(open: params[:open])
  end

  # Arrange "no contest is open to enter" for e2e/turf_monster_v2.spec.js, whose
  # subject is the notify-me modal the page opens in exactly that state
  # (NextContest). The e2e seed always has open contests, and rows a spec writes
  # outlive it (reseed does not rebuild the database), so this is a PAIR:
  #   hold: "true"   flags every open, not-yet-coming-soon contest coming_soon
  #                  and returns their slugs
  #   hold: "false"  with slugs: [...] puts exactly those back
  # The spec releases in afterEach, so a failing assertion cannot strand them.
  # update_all on purpose: it bypasses Contest::Reveal's 24-hour refusal, which
  # would otherwise refuse a seed contest close to its lock. Hold rides with
  # the flag so Contests::RevealSweepJob cannot reveal them mid-spec.
  def hold_open_contests
    if params[:hold].to_s == "false"
      slugs = Array(params[:slugs])
      Contest.where(slug: slugs).update_all(coming_soon: false, coming_soon_hold: false)
      return render json: { ok: true, released: slugs }
    end

    held = Contest.open.where(coming_soon: false)
    slugs = held.pluck(:slug)
    held.update_all(coming_soon: true, coming_soon_hold: true)
    render json: { ok: true, held: slugs }
  end

  # Put `emails` on the CURRENT drop's notify list for
  # e2e/admin_drop_announcement.spec.js, which needs owed recipients without
  # driving the public form (whose state flips at the drop). Rows go through
  # DropSignup.register, the form's own write path; no confirmation is queued.
  # Answers the list's announceable count after the write, and each row's
  # unsubscribe token (e2e/marketing_stimulus_pages.spec.js opens the emailed
  # unsubscribe page with one).
  def seed_drop_signups
    signups = Array(params[:emails]).first(20).map do |email|
      DropSignup.register(email: email, slate_key: NextSlateDrop::SLATE_KEY, source: "e2e")
    end
    render json: { ok: true, announceable: DropSignup.announceable(NextSlateDrop::SLATE_KEY).count,
                   unsubscribe_tokens: signups.select(&:persisted?).map(&:unsubscribe_token) }
  end

  # Puts the /turf-monster-v2 headline experiment in its shipped shape and
  # running (PageExperimentSeeds, reset: true), for e2e/page_experiments.spec.js.
  # Counts are left alone: the spec reads its own deltas.
  def seed_page_experiment
    experiment = PageExperimentSeeds.turf_monster_v2!(reset: true)
    render json: { ok: true, slug: experiment.slug, variants: experiment.variants.map(&:key) }
  end

  private

  def require_test_or_development
    return if Rails.env.test? || Rails.env.development?

    head :forbidden
  end

  # Put `count` spendable entry tokens in front of the CURRENT SESSION.
  #
  # KEYED ON entry_token_wallet_address, NOT User#solana_address. The two differ
  # for a combo account and the sidebar reads the former: a web2 session can only
  # spend a token held by the managed wallet, so warming the web3 key would leave
  # the badge dark and send the reader hunting for a bug in the view. This is the
  # one place this walkthrough departs from #warm_entry_tokens, which is keyed for
  # the ADMIN free-entries page and is right to be.
  #
  # NULL STORE. Development runs :null_store unless tmp/caching-dev.txt exists —
  # every write a no-op, every read nil — and display_entry_token_count is
  # cache-first, so the badge could never paint and the free-entry rung was the
  # one state that could not be reached live. Swapping in a MemoryStore is the
  # same move #warm_entry_tokens makes and carries the same caveat: it is
  # PROCESS-WIDE and outlives the request. That is bounded here by being
  # development-only and by a server restart; the page prints the live store name
  # so the swap is never invisible.
  def stage_walk_free_entries(count)
    address = entry_token_wallet_address
    if address.blank? && !onchain_session?
      keypair = Solana::Keypair.generate
      current_user.update!(web2_solana_address: keypair.to_base58,
                           encrypted_web2_solana_private_key: keypair.encrypt)
      address = current_user.web2_solana_address
    end
    return if address.blank?

    Rails.cache = ActiveSupport::Cache::MemoryStore.new if Rails.cache.is_a?(ActiveSupport::Cache::NullStore)

    # Same shape Solana::Vault.decode_entry_token returns, so the count the
    # sidebar derives is derived exactly as it is in production.
    tokens = Array.new(count) do |i|
      { pda: "pda-walk-#{i}", source_ref: "operator:quest-walk:#{i}", source: 0,
        consumed: false, consumed_at: nil, burned: false, created_at: 1_700_000_000 + i }
    end
    Rails.cache.write(Solana::Vault.entry_tokens_cache_key(address), tokens, expires_in: 30.minutes)
  end

  # OPSEC-048 e2e fixture (e2e/frozen_account_banner.spec.js): freeze or
  # unfreeze the signed-in account through User#freeze! / #unfreeze!, so the
  # audit row is written exactly as an operator's would be. Exempt from the
  # freeze gate, or a frozen spec user could never be thawed.
  public

  allow_frozen_account_writes only: :set_frozen, reason: "e2e fixture that lifts the freeze; never routed in production"

  def set_frozen
    return render json: { error: "not logged in" }, status: :unauthorized unless current_user

    if params[:frozen].to_s == "false"
      current_user.unfreeze!(reason: "e2e fixture", source: "console")
    else
      current_user.freeze!(reason: "e2e fixture", source: "console")
    end
    render json: { ok: true, slug: current_user.slug, frozen: current_user.reload.frozen? }
  end

  # The landed-entry prompt's fixture (e2e/landed_entry_prompt.spec.js): a held
  # paid entry for the signed-in player in the first open contest, the row the
  # verdict leaves when an app gate refuses a paid entry. It is written as rows
  # only; no chain is touched. `clear=true` removes this fixture's rows.
  E2E_LANDED_SIGNATURE_PREFIX = "e2e-landed-".freeze

  # The signing pages' enforce switch (SigningCsp), flipped for one spec so a
  # browser can prove what the ENFORCED strict policy refuses. Process-wide,
  # like #warm_entry_tokens' swap; #reseed puts the boot value back.
  SIGNING_CSP_ENFORCED_AT_BOOT = Rails.configuration.x.signing_csp_enforced

  # The warm navbar path: a figure in the cache the render reads, as production has for 60 seconds.
  # The same store swap as #warm_entry_tokens, undone by #reseed.
  def warm_balance
    return render json: { error: "not logged in" }, status: :unauthorized unless current_user

    Rails.cache = ActiveSupport::Cache::MemoryStore.new unless Rails.cache.is_a?(ActiveSupport::Cache::MemoryStore)
    Rails.cache.write(NavbarCacheKeys.usdc(current_user), params.fetch(:usdc).to_f)
    Rails.cache.write(NavbarCacheKeys.usdt(current_user), 0.0)
    render json: { ok: true }
  end

  # The key export page's address, as the email carries it, for the signed-in test user. It skips
  # the email, so it carries the same hard-gate as #magic_link_token.
  def wallet_export_link
    return render json: { error: "not logged in" }, status: :unauthorized unless current_user

    current_user.update!(export_initiated_at: Time.current)
    token = Rails.application.message_verifier(AccountsController::WALLET_EXPORT_TOKEN_KEY).generate(
      { user_id: current_user.id, email: current_user.email, initiated_at: current_user.export_initiated_at.to_i },
      expires_in: 30.minutes
    )
    render json: { path: wallet_export_path(token: token) }
  end

  # POST /test/agent_chat_lab {on: true}: the chat runs end to end for
  # e2e/agent_chat_voice.spec.js. The proxy talks to a contract stub on a real
  # socket, and forgery protection is ON for the page and both calls, with the
  # per-form tokens production runs (the test environment turns it off, which once
  # hid a take carrying the form's token). {on: false} puts all of it back.
  # GET answers what the stub received.
  AGENT_CHAT_LAB_CONTROLLERS = %w[PagesController AgentChatPagesController Studio::AgentChatsController Studio::VoiceTakesController].freeze

  def agent_chat_lab
    require Rails.root.join("test/support/agent_chat_contract_hub").to_s
    hub = AgentChatContractHub.shared(token: "e2e-agent-chat", answer_after: 0.6)
    if request.post?
      on = params[:on].to_s == "true"
      Studio.agent_chat_hub_url = on ? hub.url : "https://mcritchie.studio"
      Studio.agent_chat_token = on ? "e2e-agent-chat" : nil
      AGENT_CHAT_LAB_CONTROLLERS.each { |name| name.constantize.allow_forgery_protection = on }
    end
    render json: { requests: hub.requests, messages: hub.messages }
  end

  def set_signing_csp
    Rails.configuration.x.signing_csp_enforced = params[:enforced].to_s == "true"
    # pending: the gem fixes still open in the locked gems (SigningCsp::PENDING_GEM_FIXES),
    # by gem file, so a spec can tell which state of the enforce hazard it is in.
    render json: { ok: true, enforced: SigningCsp.enforced?, pending: SigningCsp.pending_gem_fixes.map(&:file) }
  end

  def set_landed_entry
    return render json: { error: "not logged in" }, status: :unauthorized unless current_user

    Entry.where("payment_signature LIKE ?", "#{E2E_LANDED_SIGNATURE_PREFIX}%").delete_all
    return render json: { ok: true, cleared: true } if params[:clear].to_s == "true"

    contest = Contest.where(status: "open").order(:id).first
    return render json: { error: "no open contest" }, status: :unprocessable_entity unless contest

    entry = Entry.create!(user: current_user, contest: contest, status: :cart, payment_state: "landed",
                          payment_rail: "managed", payment_refusal_code: "contest_full", payment_landed_at: Time.current,
                          payment_signature: "#{E2E_LANDED_SIGNATURE_PREFIX}#{SecureRandom.hex(8)}")
    render json: { ok: true, slug: entry.reload.slug, contest: contest.name }
  end
end

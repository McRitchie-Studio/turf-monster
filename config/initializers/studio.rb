# Passwordless (Lazarus audit #4): this app removed has_secure_password — email
# auth is magic-link only (wallet auth via SolanaSessionsController unchanged).
# The studio-engine User contract still requires User#authenticate, which no
# longer exists, so we opt out of the contract check. The engine's password
# SessionsController#create is fully overridden by the host (bounces to the
# magic-link flow), so no engine code path relies on #authenticate here.
Studio.validate_user_contract = false

# This app defines its own magic_link + solana routes (with extras like
# email_verification, phantom_callback, google_popup, link_wallet) in
# config/routes.rb, so the engine must NOT also draw its magic_link/solana
# routes — that would collide on the `magic_link` route NAME and crash boot.
# (studio-engine >= 0.5.1)
Studio.draw_auth_routes = false

# Magic links are Studio::Link rows (short tokens, shared model). turf-monster
# keeps its own rich /magic_link route + controller (contest landing, age-gate,
# picks), backed by Studio::Link.

# Don't let the engine draw its /l routes — turf needs its OWN gated handler.
# This app draws /l/<token> -> its own Studio::LinksController (config/routes.rb),
# whose magic-link consume goes through turf's legal-age-gated sign_up_new, NOT the
# engine's gateless one. Landing pages moved to /lp so /l is the unified
# Studio::Link entry point (magic + referral). Engine drawing /l too would re-add
# the gateless consume path.
Studio.draw_link_routes = false

# The gear sidebar's panel ids, which navbar_account_sidebar names below.
# Required rather than autoloaded: it is read at boot, so the file is on the
# autoload_lib ignore list in config/application.rb.
require_relative "../../lib/gear_sidebar_panels"

Studio.configure do |config|
  # ---- Site identity + link preview (studio-engine docs/LINK_PREVIEW.md) ----
  # The DRAFTED title and description; the operator edits them at
  # /admin/link_preview, and Studio.site_identity reads the result.
  config.site_title = "Turf Monster — Skill-Based Pick’em Contests"
  config.site_description = "Turf Monster: skill-based pick’em. Pick your teams, stack Turf Scores, and win cash prizes in contests or head-to-head against friends, with transparent, verifiable payouts."
  # The og:/twitter: tags come from the engine head (layouts/studio/_head)
  # under the default link_preview_tags = :auto, which holds them off if any
  # template under app/views mentions og:title or og:image — a comment counts.
  # test/integration/site_identity_adoption_test.rb keeps app/views clean.

  config.app_name = "Turf Monster"
  config.sticky_table_headers = true

  # Smooth-load convention (engine 0.24): same-origin view transitions +
  # turbo-cache-control no-preview metas via the engine layout contract.
  config.smooth_load = true

  # App-to-app page transitions (engine 0.125, docs/PAGE_TRANSITIONS.md in the gem).
  # Turf moves its pages right, by a Turbo visit or, on a signing page, by a full load.
  # A set direction turns smooth-load on by itself; the line above stays so a reader
  # of this file sees it. turbo:load now fires about 700ms after the swap under
  # motion, and clicks do nothing during those 700ms.
  config.page_transition_direction = :right
  # One style for the whole app, the flip, which suits a game. Guarded until the release
  # relocks an engine with the setter (/tasks/turf-sets-transition-flip).
  config.page_transition_style = :unfold if config.respond_to?(:page_transition_style=)

  # The navbar collapses on the page's scroll timeline from 768px: one header
  # height, the shrink as compositor transforms, no script per frame (engine
  # 0.111, docs/NAVBAR_SETUP.md "Scroll-Driven Collapse"). The impersonation
  # and frozen-account bars stay pinned inside the header (navbar_header_bars
  # below; engine.css, THE IN-HEADER BARS). Phones keep the --nav-p collapse.
  # (/tasks/turf-engine-navbar-timeline) The desktop links slide left with the
  # shrinking logo so their gap holds (/tasks/turf-nav-links-follow).
  config.navbar_scroll_timeline = true

  # ---- The navbar (studio-engine 0.114.0, README "Navbar items" through
  # "Brand, root hook and layer tier"; /tasks/turf-readopts-engine-navbar) ----
  # This app renders the engine's layouts/_navbar and components/_user_nav; it
  # forks neither. Everything Turf about the bar is declared here, and the two
  # seats the user nav takes as partials (the balance and the seeds bar) are
  # passed where the navbar is rendered (layouts/application).
  #
  # active: false keeps the bar as it was: the links never took the primary
  # tone on their own page. Dropping it turns on the engine's aria-current and
  # primary tone, a product call rather than a migration.
  config.navbar_links = ->(view) {
    [
      { label: "Contests", href: view.contests_path, active: false },
      { label: "Rules", href: view.turf_monster_v1_path, active: false }
    ]
  }
  # After the links in both rows, signed in and out. Each renders twice (desktop
  # nav and phone row), so neither partial may carry an id.
  config.navbar_items = %w[components/geo_badge shared/wallet_signal]
  # The ✨ free-entry badge on the avatar's upper-left corner.
  config.navbar_avatar_badge = "components/entry_token_badge"

  # The logo is the 192px app icon drawn at 48, and the wordmark is two words:
  # "Turf" and the tm-wordmark "Monster". Tailwind's root scan reads this file,
  # but a class named here must still be one application.css defines outright,
  # as .tm-wordmark is, never a utility only this file names (README: "The word
  # classes live in the host's initializer").
  config.navbar_brand = {
    logo: "/icon-192.png", logo_size: 48, alt: "Turf Monster",
    words: [{ text: "Turf" }, { text: "Monster", class: "tm-wordmark" }]
  }
  # data-navbar-root on the header (live and preview), and the live header on
  # the shared layer scale's --z-nav, under --z-modal, not a bare z-50.
  config.navbar_root_hook = true
  config.navbar_z_tier = true

  # One Sign in, and it opens the in-page auth modal at the credentials step
  # (login and signup are one create-or-login flow: magic link, Google and
  # wallet all find or create). /signin is its href, the no-JS fallback.
  config.navbar_signed_out_cta = ->(view) {
    { label: "Sign in", path: view.signin_path, sign_in_link: false,
      modal: { id: "auth", props: { step: "credentials", mode: "signup", submitting: nil,
                                    formError: "", phantomError: "", googleError: "" } } }
  }

  # Inside the pinned header, so they never scroll away. The impersonation bar
  # is an OPSEC control (OPSEC-046): its "Return to <admin>" is a JS-free
  # button_to, and an admin who scrolls must keep both the warning and the way
  # out. The frozen-account bar (OPSEC-048) rides with it.
  #
  # THIS CALLABLE MUST NOT RAISE. A raising callable drops EVERY header bar for
  # that render (reported once), and the impersonation escape would vanish with
  # no trace on the page. So each lookup is guarded on its own: a page whose
  # controller lacks a helper, or a lookup that fails, loses only its own bar.
  config.navbar_header_bars = ->(view) {
    # ErrorLog, the house sink, and never a raise from the report itself.
    report = ->(e) { ErrorLog.capture!(e) rescue nil }
    bars = []
    impersonating = begin
      view.respond_to?(:impersonating?) && view.impersonating? && view.true_user
    rescue StandardError => e
      report.call(e)
      false
    end
    if impersonating
      bars << { partial: "studio/banners/impersonation",
                locals: { impersonated_user: view.current_user, admin_user: view.true_user,
                          stop_path: view.admin_stop_impersonating_path } }
    end
    frozen = begin
      view.respond_to?(:account_frozen?) && view.account_frozen?
    rescue StandardError => e
      report.call(e)
      false
    end
    bars << "shared/frozen_account_banner" if frozen
    bars
  }

  # The menu is the gear sidebar, not the admin dropdown or the engine's link
  # sidebar: its trigger takes the dropdown's seat in the icon rail and the
  # phone row (it carries no id; it renders in both), and the name and avatar
  # are one button that toggles $store.sidebars.gearOpen. The panel ids are
  # GearSidebarPanels (lib/gear_sidebar_panels.rb).
  config.navbar_menu_trigger = "components/gear_sidebar_trigger"
  config.navbar_account_sidebar = { flag: "gearOpen", controls: GearSidebarPanels::IDS }
  # NO PHONE NAME (navbar_phone_name stays false): below 768px the name is
  # screen-reader text and the avatar stands alone, as on every engine navbar.
  # Measured beside the avatar (before navbar_name_in_rows), the name took the
  # seeds bar's width: its 8rem floor ran 24px under the name at 390px and
  # 46px at 320px. Over the seeds bar it would share row 1 with the balance
  # instead; turning it on is a separate, measured change.
  # The navbar has always said display_name, never the engine's first name.
  config.navbar_user_name = :display_name
  # THE NAME STACKS OVER THE SEEDS BAR (/tasks/turf-navbar-name-stacks-over-level),
  # as it did before this app adopted the engine's user nav: the name ends
  # row 1 after the moon and gear, directly over the seeds bar's Level, and the
  # avatar stands alone beside both rows. The name is its own button that opens
  # the gear sidebar, as the avatar does. Guarded: studio-engine releases before
  # the one that adds navbar_name_in_rows have no writer, and keep the name
  # beside the avatar (application.css, THE NAME GIVES WAY, caps it either way).
  config.navbar_name_in_rows = true if config.respond_to?(:navbar_name_in_rows=)

  # nav_spinner_min_ms is a minimum DISPLAY FLOOR, not a timeout: the engine
  # computes remaining = max(0, min_ms - elapsed), so a slow op (Solana RPC
  # included) already exceeds any floor and is unaffected — the floor only
  # pads FAST navigations so a sub-floor load doesn't flash the spinner.
  # Per the engine's smooth-load guidance, drop it to 300ms so fast loads
  # absorb flicker without the spinner lingering after every turbo:load.
  config.nav_spinner_min_ms = 300
  config.session_key = :turf_user_id
  config.welcome_message = ->(user) { "Welcome to Turf Monster, #{user.display_name}!" }
  # Passwordless: email auth is magic-link only. Permit just :email (+ funnel
  # reference) so the engine's POST /signup path can't choke on now-unsupported
  # password params (there is no password= setter anymore).
  config.registration_params = [:email, :reference]
  config.configure_new_user = ->(user) { }
  config.configure_sso_user = ->(user) { }

  # On-chain app: Solana wallet auth (SIWS) + USDC/seeds/vault, plus the
  # seeds→levels system. Without :web3 the engine hides the wallet sign-in
  # button (auth_method?(:wallet) && feature?(:web3)) and marks Web3 surfaces
  # disabled on this app.
  config.features = %i[web3 leveling]

  # Passwordless + wallet: magic-link, Google OAuth, and Solana wallet are all
  # real sign-in methods (no password). Equals the engine default — pinned
  # explicitly so a future default change can't silently drop wallet.
  config.auth_methods = %i[magic_link google wallet]

  # WHICH column a wallet signs in with. Declaring :wallet above is only half the
  # statement — the engine will not guess the column, and until this line existed
  # Studio::OauthIdentity.wallet_present? was always false here, so a wallet-only
  # account reported NO remaining sign-in method and was refused a Google unlink
  # that User#has_authentication_method explicitly permits.
  #
  # :web3_solana_address, NOT :solana_address. That reader is
  # `web3_solana_address || web2_solana_address`, and the web2 address is
  # CUSTODIAL — held by the platform, with no signer. Naming it here would count
  # an address nobody can sign with as a way back into the account and permit an
  # unlink that orphans it. test/initializers/studio_wallet_method_test.rb asserts
  # that property rather than this spelling.
  config.wallet_address_method = :web3_solana_address

  # THE PHANTOM CALLBACK'S ON-PAGE DEBUG SINK. Restores exactly what this app had
  # before /tasks/adopt-engine-phantom-deeplink deleted its fork of the callback
  # view. The engine DEFAULTS THIS OFF and the default is the point: the sink
  # prints phantom_dl_secret's presence and every other phantom_dl_* key to the
  # page and the console on every mobile sign-in, so a capability sitting next to
  # a signing key is opted into, never defaulted on.
  #
  # AppFlags.live_production? is production-AND-not-QA — the same predicate the
  # OPSEC-020 kill-switches use — so QA keeps its debugging. Rails.env.production?
  # is NOT a substitute: a Heroku QA dyno runs RAILS_ENV=production, which would
  # take QA's debugging away silently. Omitting this line loses the sink the same
  # silent way, which is why test/integration/phantom_callback_debug_gate_test.rb
  # asserts BOTH branches rather than only the production one.
  #
  # The value never leaks even when the sink renders: the callback redacts
  # SECRET_KEYS at the point of display (test/lib/phantom_callback_secret_redaction_js_test.rb).
  config.wallet_debug_sink = -> { !AppFlags.live_production? }

  # THE PROFILE PAGE'S ROWS: the engine's defaults, plus this app's own Quests card.
  #
  # THE NEWSLETTER ROW IS BACK. It was held off this page because the engine's row
  # writes joined_email_list_at directly, and this app's 25-seed welcome bonus is
  # gated on User#first_newsletter_join? — literally `joined_email_list_at.nil?`.
  # A subscribe on /profile therefore set the column, granted no seeds, and left
  # the bonus unclaimable forever. Studio.after_newsletter_change (engine 0.53.0)
  # closes that: the grant now runs from the callback below, so joining from
  # either page pays exactly once. See the callback for the ordering that makes
  # `first_join` meaningful.
  #
  # QUESTS ARE THIS APP'S OWN, and the engine has no concept of them by design —
  # they are seeds-shaped, and seeds do not belong in a gem four other apps
  # install. The registry takes a host row naming a host partial, so the card that
  # already renders on /account renders here unchanged.
  #
  # Composed against Studio.default_profile_sections rather than a literal list,
  # so a row the engine adds later arrives here automatically.
  config.profile_sections = lambda do |_view|
    # THIS APP REPLACES THE ENGINE'S NEWSLETTER ROW WITH ITS OWN. The engine's is
    # a plain form plus a confirm dialog — right for an app with no rewards, wrong
    # for this one, where joining is worth 25 seeds and leaving costs them. This
    # app already walks people through that with a five-modal flow (subscribe →
    # success, unsubscribe-confirm → goodbye, plus the web3 email capture), all
    # registered on the shared $store.modals host in layouts/application.html.erb
    # and therefore already mounted on /profile.
    #
    # Replaced by KEY rather than rejected-and-appended, so it keeps the engine's
    # POSITION in the list instead of being shuffled to the end.
    ours = { key: :newsletter, title: "Newsletter", page: :show,
             partial: "accounts/newsletter_section" }

    rows = Studio.default_profile_sections.map do |section|
      section[:key] == :newsletter ? ours : section
    end

    # THE WEB3 ROWS, and the direction they represent. /profile is this app's new
    # account page and /account is being emptied onto it a card at a time
    # (operator's call) — these two are that migration, not a duplication: both
    # pages render the SAME partial, so there is one implementation to keep right
    # while the two pages coexist.
    #
    # NONE OF IT BELONGS IN THE ENGINE. Wallets, entry tokens and seeds are this
    # app's, the same ruling that kept quests out — a gem four other apps install
    # has no business knowing what a seed is.
    rows + [
      # THE WALLET KEEPS ITS TITLE, so the row supplies an h2 and the partial
      # stays chrome-free. It self-gates on solana_connected? and offers the
      # CONNECT button when there is no wallet, which is why there is no `if:`
      # here: a row-level gate would drop the card entirely and leave an account
      # with no wallet no way to link one from this page.
      { key: :solana_wallet, title: "Solana Wallet", page: :show,
        partial: "accounts/solana_wallet_section" },

      # THE REFERRAL ROW HAS NO TITLE, deliberately. Its heading carries an info
      # toggle and three share targets, which a section title cannot express — so
      # the partial keeps its own header and the row renders the card around it.
      # `title:` omitted rather than blank: the engine's row only emits an h2
      # `if section[:title].present?`.
      { key: :referral, page: :show, partial: "accounts/referral_section" },

      # QUESTS ARE THIS APP'S OWN and the engine has no concept of them by design —
      # they are seeds-shaped, and seeds do not belong in a gem four other apps
      # install.
      { key: :quests, title: "Quests", page: :show, partial: "accounts/quests" }
    ]
  end

  # THE SEEDS HALF OF A NEWSLETTER JOIN, which the engine deliberately knows
  # nothing about.
  #
  # `first_join` is computed by the engine BEFORE it writes the column — asked
  # afterwards it would always be false and this bonus could never be paid.
  #
  # A SAFETY NET, NOT THE MECHANISM — and worth knowing which. Both cards on both
  # pages open this app's modals, which POST to newsletter_subscribe_path and are
  # granted seeds by NewsletterController directly. Nothing in the UI reaches the
  # engine's POST /profile/newsletter, so this callback does not fire today.
  #
  # It is wired anyway because the engine's route is public and may grow its own
  # UI, and a subscribe arriving there WITHOUT this would set joined_email_list_at,
  # grant nothing, and burn first_newsletter_join? forever — the exact bug the row
  # was held off /profile for.
  #
  # NO DOUBLE GRANT either way: the two paths are disjoint, both call the same
  # NewsletterSeedGrant, and the on-chain SeedGrant[newsletter] PDA refuses a
  # second grant regardless — so the worst case of any mistake here is a no-op,
  # never a double payout.
  config.after_newsletter_change = lambda do |user, subscribed:, first_join:|
    NewsletterSeedGrant.call(user) if subscribed && first_join
  end

  # Resend sends from team@mcritchie.studio (every app does; a client's own
  # domain is a tier upgrade). The engine ignores the retired ses_from:, and
  # with no resend_from: it would default to "<app_name> <team@...>", so the
  # name is pinned here to match ApplicationMailer::RESEND_FROM.
  config.mailer_from = Studio.mailer_from_for_transport(
    resend_from: "McRitchie Studio <team@mcritchie.studio>"
  )

  config.theme_logos = [
    { file: "favicon.png",   title: "Favicon" },
    { file: "logo.png",      title: "Navbar Logo" },
    { file: "logo.jpeg",     title: "Auth Logo" },
  ]

  # Theme: green primary, violet as accent2.
  #
  # The primary is #2E7D32, darkened from #4BAF50 on 2026-09-16 by Mr.
  # McRitchie's decision (task primary-button-fails-contrast). The house
  # .btn-primary is a white label on this fill, and #4BAF50 measured 2.78:1,
  # below WCAG AA's 4.5:1. #2E7D32 clears it at 5.13:1 at rest and 8.46:1 on the
  # engine's 30%-darker hover. Every other FILL of the primary darkens with it,
  # which was the point of the choice. Green TEXT does not use this value: it
  # reads --color-primary-ink (app/assets/tailwind/application.css), because
  # #2E7D32 as text on the dark theme measures only 2.18:1 on a card.
  #
  # Two things to know before changing it again. A ThemeSetting row saved from
  # /admin/theme overrides this value per environment. And
  # test/views/primary_button_contrast_test.rb measures the label on the
  # resolved fill, so a lighter green fails there rather than in production.
  config.theme_primary = "#2E7D32"

  # Success is the same green, for the same reason. Unset, it fell back to the
  # engine default #4BAF50, where btn-success's white label measured 2.78:1. On
  # #2E7D32 it is 5.13:1. Success TEXT is not this colour: the engine derives
  # --color-success-ink from it per theme (#8AB68C dark, #286C2B light).
  config.theme_success = "#2E7D32"
  config.theme_accent = "#8E82FE"

  # The type scale (task turf-adopts-type-scale): the base sizes and weights the
  # theme tag hands every text-* class (app/assets/tailwind/type_scale.css). Turf
  # has no installed kit.json, so these are the `turf` brand kit's four settings
  # as the hub computes them (Logos::TypeScale#engine_settings on the hub's
  # /logos/turf Type Scale card): 16px public base, 14px inside `type-dense`
  # (admin pages), Montserrat 800 for title/heading, Montserrat 500 for text.
  # brand-kit-rollout step 4a replaces these four lines on a kit reinstall.
  config.type_base = 16
  config.type_dense_base = 14
  config.type_display_weight = 800
  config.type_text_weight = 500

  # S3 — overrides engine default ("mcritchie-studio") to use this app's bucket
  # Draw the shared email manager at /admin/emails (studio-engine). Turf Monster
  # used to own this path with its own Admin::EmailsController; that page and its
  # routes are gone, so the engine's — which does everything the old one did plus
  # banner management — takes the URL.
  config.draw_admin_emails_routes = true

  # The header-image generator, linked from the top of /admin/emails: where a new
  # email's banner is made (the hub's email-image SOP and /email_images pages).
  # GUARDED: the setting arrives with studio-engine's email-manager-generator-link
  # task, unreleased as of this line. Until this app's pinned engine defines it,
  # the guard makes this a no-op; once it does, the link appears with no further
  # change here. If the engine ships the setting under another name, rename it
  # here (both the guard and the setter).
  if config.respond_to?(:email_manager_generator_url=)
    config.email_manager_generator_url = "https://mcritchie.studio/email_images/generator/turf-monster"
  end

  # Draw the engine's first-name onboarding endpoints. This app used to own both
  # routes and their controller; they are deleted in the same change, which is
  # what frees the names for the gem. The engine's flag is opt-in precisely
  # BECAUSE this app held them — drawing them here before the deletion would
  # raise `Invalid route name, already in use` at route-load and take down every
  # route in the app.
  config.draw_onboarding_routes = true

  # What the engine's endpoints report back as still-remaining after the name is
  # saved or skipped. The engine owns the STEP; this app owns the SEQUENCE, and
  # this is that seam — turf walks first name → age → wallet, which means nothing
  # in a hub app.
  #
  # (It used to pass `welcome: false` here, since that beat was behind us by
  # definition once a first-name call was being answered. The welcome step was
  # retired on 2026-08-15 and OnboardingFlow no longer takes the argument.)
  config.onboarding_steps_resolver = lambda { |user, session|
    OnboardingFlow.steps_for(
      user,
      skipped_first_name: session[Studio::FIRST_NAME_SKIP_SESSION_KEY] == true,
      age_gate_enabled: AppFlags.age_gate?
    )
  }

  config.s3_bucket_prefix = "turf-monster"

  # Studio::S3 is Cloudflare R2, always. In production (QA included) a missing
  # R2_* variable raises HERE, at boot, naming the variable; a keyless test or
  # development boot gets an endpoint that cannot resolve. lib/storage_backend.rb.
  StorageBackend.verify!
  StorageBackend.studio_s3_settings.each { |name, value| config.public_send("#{name}=", value) }

  # SEED ASSETS REFERENCE PRODUCTION (studio-engine >= 0.103.0). NFL headshots
  # are seed assets: they live in turf-monster-production, and a laptop, desk or
  # QA process records a REFERENCE to production's copy (ImageCache stored_in
  # "production", served from this host) instead of uploading a duplicate into
  # the dev bucket. Studio::ImageCache.reference_or_cache! reads this knob; real
  # production never does, so production's uploads are unchanged.
  #
  # Nil in test: with it unset reference_or_cache! IS cache!, so the suite never
  # sends a live HEAD to production. A test that needs it sets it and stubs the
  # S3 client (test/services/nflverse/headshot_reference_test.rb).
  config.s3_production_public_url = StorageBackend::PRODUCTION_PUBLIC_URL unless Rails.env.test?

  # ---- Geo (studio-engine >= 0.57 — see the gem's docs/GEO.md) -------------
  #
  # This app used to carry the whole stack: GeoSetting, GeoHelper,
  # GeoSettingsController, the badge, the geocoder initializer and the detection
  # methods on ApplicationController. All of it is the engine's now; what stays
  # here is the POLICY, and in the controllers, the DECISION of what to lock.

  config.geo_home_country = "US"

  # The legal exclusion list this app enforces before an operator has saved one
  # at /admin/geo. CA was added 2026-06 (underwriting compliance): the 2025
  # California AG opinion treats paid fantasy contests as unlawful, so it sits
  # alongside the legacy DFS-prohibited states.
  #
  # NOTE, unchanged by this move: seeds use find_or_create_by!, so an EXISTING
  # row (production) does NOT pick up an addition here — the operator must add it
  # at /admin/geo before relying on it.
  config.geo_default_banned_subdivisions = %w[WA ID MT LA AZ HI NV CA]

  # Loopback never geocodes, so without this every geo-gated feature (the CDP
  # ramp catalog, the entry gate) fails closed on a developer's own machine.
  config.geo_development_region = ENV.fetch("DEV_GEO_STATE", "CO")

  # /admin/geo's simulator pins a session to a blocked state so the blocked
  # experience can be walked without a VPN. WA, because that is the state the
  # e2e specs drive.
  config.geo_simulated_region = "US-WA"

  # The copy a blocked visitor reads. "state" rather than the engine default's
  # "area": this app's rules are US state rules, and that is the word the Terms
  # and /state-eligibility use.
  config.geo_blocked_message = lambda { |subdivision, _country|
    place = subdivision.present? ? " (#{subdivision})" : ""
    "This feature is not available in your state#{place}."
  }

  # Draw /admin/geo + /geo/check from the engine. Opt-in there because THIS app
  # owned all four helper names until the routes above were deleted.
  config.draw_geo_routes = true

  # ---- Site footer (studio-engine docs/SITE_FOOTER.md) ----
  # The engine's footer, rendered by `studio_site_footer` at the end of the
  # application layout. It exists for SITE LEGITIMACY as much as navigation:
  # wallet scanners, link unfurlers and payment underwriters judge a new domain
  # by whether it links About, Contact, Terms, Privacy, Responsible Gaming and
  # State Eligibility. Dropping any of those links is a regression with business
  # consequences; test/integration/site_footer_test.rb pins all sixteen, and the admin-only Chat.
  #
  # NO ADDRESS, NO MAP, NO PHONE, by the operator's instruction.
  # Without `address:` the engine renders no Location band and never requests
  # Leaflet or a map tile, so the content security policy needs no change.
  #
  # FUTURE: a business mailing address goes here once the registered agent / PO
  # box exists. Card-processor underwriters
  # require one before the applications (the application answers, kept in private records).
  # Add it as `address: { street:, city_line: }` with no lat/lng, which gives the
  # Location band and still no map.
  config.site_footer = ->(view) {
    {
      # The © line prints "© <year> <name>", and the engine has no separate
      # copyright key, so the name carries the old line's sentence. The legal
      # line above it carries "Play responsibly", linked.
      name: "McRitchie Studio. Turf Monster is a game of skill.",
      wordmark: %w[Turf Monster],
      # The 45KB brand icon brand_logo uses, not the 1.3MB navbar logo.png the
      # engine would otherwise pick.
      logo: "/icon-192.png",
      home_path: view.root_path,
      # The engine prints the tagline as escaped text, so it cannot hold a link:
      # "transparency pages" is the Transparency column's first link instead.
      tagline: "Skill-based World Cup pick’em contests. Pick up to 6 matchups, stack Turf Scores, " \
               "and win cash prizes — with every payout verifiable on our transparency pages.",
      email: "alex@turfmonster.media",
      # No social row: Turf Monster has no profile handles on record.
      columns: [
        [ "Play", [ [ "Contests", view.contests_path ],
                    [ "Rules", view.turf_monster_v1_path ],
                    [ "NFL Totals", view.nfl_team_totals_path ],
                    [ "How to Play", view.help_how_to_play_path ],
                    [ "Help Center", view.help_path ],
                    [ "Play with AI", view.agents_path ] ] ],
        [ "Transparency", [ [ "Transparency Center", view.transparency_path ],
                            [ "Proof of Reserves", view.proof_of_reserves_path ],
                            [ "Smart Contract", view.contract_path ],
                            [ "Phantom Wallet", view.help_phantom_path ] ] ],
        [ "Company", [ [ "About", view.about_path ],
                       [ "Contact", view.contact_path ],
                       [ "Terms of Service", view.terms_path ],
                       [ "Privacy Policy", view.privacy_path ],
                       [ "Responsible Gaming", view.responsible_gaming_path ],
                       [ "State Eligibility", view.state_eligibility_path ],
                       [ "Marketing Kit", view.studio_marketing_kit_path ] ] ]
      ],
      legal: [ [ "Terms of Service", view.terms_path ],
               [ "Privacy Policy", view.privacy_path ],
               [ "Play responsibly", view.responsible_gaming_path ] ]
    }
  }

  # WHERE IT SHOWS: on every page the application layout renders, for a visitor
  # and a signed-in viewer alike, exactly as the hand-built footer it replaced.
  # The engine's default would hide it from signed-in viewers outside
  # `site_footer_controllers`, which would take the legitimacy links off every
  # signed-in page, so the rule is replaced rather than narrowed. The pages that
  # have no footer are the ones that never render this layout: the landing
  # funnel (layout "landing", kept bare to hold the visitor on its CTA), the
  # magic-link confirm page (layout "loading"), and the layout-false responses.
  config.site_footer_visible = ->(_view) { true }

  # ---- The agent chat and talking by voice (docs/AGENT_CHAT.md, this repo's and
  # the gem's). Turf's own soul answers on /chat, for admins only while it is
  # tested. Opening it to players is a separate, later decision.
  #
  # THE GATE IS agent_chat_allowed, not the footer link: the engine's /agent_chat
  # routes skip sign-in, so with AGENT_CHAT_TOKEN set anyone could POST there and
  # the hub would answer. It must stay in code before that token reaches
  # production. The page, the footer's Chat link and the microphone all follow it.
  # The hub must list this app for the soul: config/agent_routes.yml, web: apps:.
  config.agent_chat_souls = %w[turf_monster]
  config.agent_chat_allowed = ->(user) { user&.admin? }

  # Draws POST /voice/takes. Without STUDIO_VOICE_OPENAI_API_KEY a take answers
  # the 503 not_configured line and nothing crashes.
  config.voice_transcription = true

  # A SHARED counter: per-process memory lets each dyno count alone. In production
  # this is the Redis cache rack-attack counts in. In test it is a NullStore, which
  # the engine replaces with a per-process store, so no test needs Redis.
  config.voice_takes_rate_limit = { to: 20, within: 600, store: Rack::Attack.cache.store }

  # Turf has no column headed Contact (Contact is a link under Company), so the
  # engine adds a Contact column last, for a viewer agent_chat_allowed lets in.
  # test/integration/site_footer_test.rb pins both footers.
  config.site_footer_chat_path = "/chat"
end

# Which transcriber a take goes to, as a plain module so
# test/initializers/agent_chat_config_test.rb can ask each case. QA runs
# RAILS_ENV=production, where the engine's own default is the real, paid
# transcriber, so QA is the mock in code, and STUDIO_VOICE_TRANSCRIBER can still
# choose. nil everywhere else leaves it to the engine: that variable, else openai
# in production and mock elsewhere.
module TurfVoiceConfig
  def self.transcriber(qa: Studio.qa_environment?, env: ENV)
    qa ? (env["STUDIO_VOICE_TRANSCRIBER"].presence || "mock") : nil
  end
end

Studio.voice_transcriber = TurfVoiceConfig.transcriber

# The site identity's image service: public-read, like LandingPage#og_image and
# the retired SiteSetting#default_og_image, so og:image is the bucket's own
# permanent URL. Set in to_prepare, not in the configure block above, because
# OgImageAttachable is an autoloaded app constant that does not exist yet while
# initializers run; to_prepare runs after the autoloaders are ready and BEFORE
# eager loading, so it is set by the time Studio::SiteIdentity's
# has_one_attached reads it (once, at class load).
Rails.application.config.to_prepare do
  Studio.link_preview_image_service = OgImageAttachable::PUBLIC_OG_SERVICE
end

# Liquid glass, as on the hub (engine.css, THE GLASS SURFACES and THE GLASS SIDEBAR): translucent
# cards over an ambient page, a blurred navbar, lit buttons. The root carries the attribute through
# layouts/application, and the gear sidebar reads sidebar_style. Guarded until the release relocks
# past the Gemfile's floor. At the file's end, so the citations into this file hold.
# (/tasks/turf-adopts-glass-style)
Studio.surface_style = :glass if Studio.respond_to?(:surface_style=)
Studio.sidebar_style = :glass if Studio.respond_to?(:sidebar_style=)

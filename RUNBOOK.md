# Runbook -- Turf Monster

Troubleshooting guide for autonomous agents. Format: problem, diagnosis, fix.

## Heroku Deploy Failures

**Post-deploy smoke checklist**
- Diagnosis: A deploy is not done until the new release, payment flags, public
  URLs, and email delivery path are proven.
- Fix:
  1. Confirm the current release: `heroku releases --app turf-monster-mainnet`.
  2. Confirm release output has no boot failure:
     `heroku releases:output <release> --app turf-monster-mainnet`.
  3. Check public URLs:
     `https://turfmonster.media/up`,
     `https://turfmonster.media/contests/world-cup-week-3-contest`, and
     legacy alias `https://app.turfmonster.media/up`.
  4. Confirm payment gates in a production runner: `PAYMENT_PROVIDER=none`,
     `Payments.stripe?=false`, `Payments.paypal_checkout?=false`,
     `AppFlags.cdp_ramp?=true`, and `AppFlags.web2_usdc_entry?=true` unless
     the operator intentionally changed them.
  5. Trigger a real magic-link request through `/signin`; then confirm the
     matching `EmailDeliveryJob` finishes in worker logs. A JSON success
     response from `/magic_link` proves only that the send intent was accepted.

**Build error: Tailwind CSS compilation**
- Diagnosis: `assets:precompile` fails. Usually a new CSS class that references undefined variables or syntax error in `app/assets/tailwind/application.css`.
- Fix: `bin/rails tailwindcss:build` locally to reproduce. Fix the CSS. Redeploy.

**Build warning: Heroku selected an unpinned Node**
- Diagnosis: Heroku logs `Installing a default version ... of Node.js`.
- Fix: Keep the root `package.json` `engines.node` pinned to the repo-supported
  version (`22.x`). Production should have buildpacks ordered `heroku/nodejs`
  then `heroku/ruby`; if the warning returns, check
  `heroku buildpacks --app turf-monster-mainnet` before deploying again.

**Sentry warning: Dyno Metadata disabled**
- Diagnosis: Release output says Sentry cannot detect releases on Heroku.
- Fix: Heroku runtime dyno metadata should be enabled for
  `turf-monster-mainnet`. If the warning returns, run
  `heroku labs --app turf-monster-mainnet` and confirm
  `runtime-dyno-metadata` is on, then restart or redeploy so dynos pick up the
  metadata env.

**Missing env vars on Heroku**
- Diagnosis: App crashes on boot. Check `heroku logs --tail --app turf-monster-mainnet`.
- Fix: Compare `heroku config --app turf-monster-mainnet` against
  `.env.example`, then use the owning docs for provider-specific values:
  `docs/email-delivery.md` for mail, `docs/SOLANA.md` for Solana, and
  `docs/CDP_RAMP_INTEGRATION.md` for Coinbase CDP. Boot fails closed without
  `MANAGED_WALLET_ENCRYPTION_KEY` (OPSEC-015), `EXPECTED_IDL_HASH`
  (OPSEC-014), or any of the three Solana cluster vars —
  `SOLANA_PROGRAM_ID`, `SOLANA_NETWORK`, `SOLANA_RPC_URL` (OPSEC-012 and
  siblings). The Solana three raise during eager load, so the refusal names
  the variable and arrives before the boot-time IDL and network-alignment
  checks; it also fires during slug compile, where the same production eager
  load runs. Set missing values with
  `heroku config:set KEY=value --app turf-monster-mainnet`.

**Deploy pre-flight: "Signer isolation finding" or "Signer isolation refused"**
- Diagnosis: `bin/deploy` asked `lib/solana/signer_isolation.rb` whether each
  app's `SOLANA_ADMIN_KEY` is its own environment's system wallet
  (`config/solana_signers.yml`). The report names public keys only.
- "finding ... (warn mode — deploy continues)": a key is not its environment's
  own. Nothing was blocked, but it is a real finding now: QA has held its own
  key (`2eGs…`) since release v276, so both apps should read OK.
- "refused ... (enforce mode)": enforcement is on and a key is not its
  environment's own. Fix the key, not the guard, by following
  `docs/qa-signing-key-rotation.md`. Do not relax `mode:` to push a deploy
  through. `--skip-checks` bypasses it like any other pre-flight, so use it only
  for a deploy that is itself the remediation, and say so.
- "refused: config/solana_signers.yml could not be read": the registry is
  missing, not YAML, or the wrong shape. This refuses in warn mode too, because
  the file is where `enforce` is committed and a broken one cannot prove warn.
  Fix the file; `ruby lib/solana/signer_isolation.rb --list-apps` names the fault.
- "guard did not run": the check crashed on a readable registry. The deploy
  continued unchecked, so re-run `ruby lib/solana/signer_isolation.rb --list-apps`
  to see why.

**Magic-link request succeeds but email never arrives**
- Diagnosis: `/magic_link` returns `{"success":true}` but Sidekiq logs show a
  provider error, often `Resend::Error: The <domain> domain is not verified`.
- Fix: Keep `RESEND_MAILER_FROM="McRitchie Studio <team@mcritchie.studio>"`
  while SES is sandboxed. Confirm `mcritchie.studio` is verified in the Resend
  account behind `RESEND_API_KEY`; the required public DNS records are:
  `TXT resend._domainkey.mcritchie.studio`, `MX send.mcritchie.studio`, and
  `TXT send.mcritchie.studio`. Trigger Resend verification and wait for status
  `verified`, then retry `EmailDelivery.resend_unsent!` or request a fresh
  magic link.

**Migration fails**
- Diagnosis: `heroku run bin/rails db:migrate --app turf-monster-mainnet` errors. Check exact SQL error in logs.
- Fix: Connect via `heroku pg:psql --app turf-monster-mainnet` to inspect state. If partially applied, check `schema_migrations` table.

## Asset pipeline (Propshaft)

Turf serves assets through **Propshaft** with **importmap-rails** and
**tailwindcss-rails**; Sprockets was removed on 2026-10-25 (task
`turf-moves-to-propshaft`; the recipe is rolio's `docs/RUNBOOK.md`). Every file
under `app/assets/*` (except the Tailwind source in `app/assets/tailwind`, which
tailwindcss-rails excludes), `app/javascript`, `vendor/javascript`, and every
engine's `app/assets/*` is an asset, served at `/assets/<name>-<8 hex>.<ext>`.
There is no `manifest.js`, no precompile list and no `*= require` directive.

- **`app/assets/stylesheets/application.css` must stay.** studio-engine's shared
  head (`layouts/studio/_head.html.erb`) links `"tailwind"` and `"application"`
  by name. It is plain CSS, served raw.
- **Precompile locally:** `RAILS_ENV=production SECRET_KEY_BASE_DUMMY=1 bin/rails
  assets:precompile` needs the production boot vars too; the `Dockerfile`'s
  precompile line carries the build-time dummies (`MANAGED_WALLET_ENCRYPTION_KEY`,
  the four `R2_*`, `SOLANA_*`). Nothing is called. It writes `public/assets/.manifest.json`, the digested files, and a
  `.gz` beside each digested css/js (`assets:precompress`,
  `lib/tasks/precompressed_assets.rake`). `assets:clean` also prunes a `.gz`
  whose source is gone.
- **Clean up** with `bin/rails assets:clobber` (nothing under `public/assets` is
  tracked), then `bin/rails tailwindcss:build`: tailwindcss-rails hooks clobber
  and deletes `app/assets/builds/tailwind.css` too. While a `.manifest.json` sits
  in `public/assets`, dev and test serve the precompiled copies, not your edits.
- **Cache:** `DigestedAssetCache` (`lib/digested_asset_cache.rb`) gives a
  digested path (8 hex) a year, immutable; everything else under `public/` a week.
- **Silent failures:** importmap-rails drops a pin whose file is missing, and a
  missing stylesheet raises only at render. Guards: `test/lib/asset_pipeline_test.rb`,
  `test/integration/asset_urls_test.rb`, `test/lib/precompressed_assets_test.rb`,
  `test/integration/precompressed_asset_serving_test.rb`.

## Responses Not Compressed (or Compression Misbehaving)

- Diagnosis: `curl -s -o /dev/null -D - -H 'Accept-Encoding: gzip' https://turfmonster.media/turf-monster-v2` should show `content-encoding: gzip` and `vary: ...Accept-Encoding`. Cloudflare is DNS-only for this domain, so the app (Rack::Deflater, `lib/response_compression.rb`) is the only thing that compresses HTML/JSON; assets come pre-gzipped via ActionDispatch::Static, from the `.gz` that `assets:precompress` writes beside each digested `.css`/`.js` at build time (Propshaft writes none itself; `lib/precompressed_assets.rb`). Check one: `curl -s -o /dev/null -D - -H 'Accept-Encoding: gzip' https://turfmonster.media/assets/<tailwind-xxxxxxxx.css>` (the name from the page source) shows `content-encoding: gzip` and `cache-control: ... immutable`. An asset with no `.gz` goes out uncompressed: Static answers before Deflater, so Deflater never sees it. Bodies under 1 KB, streams, files, images, video, archives, PDFs and fonts are skipped on purpose.
- Fix: If compression breaks a client, turn it off without a deploy: `heroku config:set COMPRESS_RESPONSES=0 --app <app>` (restarts the dynos), then fix the policy in `lib/response_compression.rb`. Unset the var to restore the default.

## Not-Found Page Missing (Plain 404)

- Diagnosis: in QA and production a lost visitor sees the friendly not-found page inside Turf's layout, status 404: `config.exceptions_app = Studio::ExceptionsApp.new` in `config/application.rb` (studio-engine `docs/NOT_FOUND_PAGE.md`). If the page cannot render, `public/404.html` answers instead (still 404, same words, no navbar), and the log says `[studio.not_found] the page fell back to public/404.html: <reason>`. A stale session (OPSEC-045's forced logout) falls back on purpose. JSON keeps `{"status":404,"error":"Not Found"}`; `/api/*` keeps its own `api/v1/errors#not_found` body.
- Fix: read the reason in the log line. Which global before_actions the page skips, and why, is in `config/initializers/not_found_page.rb`; `test/integration/not_found_page_test.rb` proves each. Preview it on a desk with `ENABLE_ERROR_PAGES=1 bin/rails server`.

## Solana RPC Errors

**Rate limit (HTTP 429)**
- Diagnosis: `Solana::Client` retries automatically but exhausts retries. Logs show `429 Too Many Requests`.
- Fix: Check `SOLANA_RPC_URL`. Public RPC rate-limits aggressively. Switch to a provider RPC (QuickNode, Helius). Set via `heroku config:set SOLANA_RPC_URL=<provider_url> --app turf-monster-mainnet`.
- A browser never calls a Solana RPC: every wallet-signed transaction is sent and confirmed by the server through `SOLANA_RPC_URL`. `SOLANA_PUBLIC_RPC_URL` is retired and read by nothing. A JSON-RPC request in a browser console is a regression: `test/integration/no_browser_rpc_guard_test.rb`.
- **Emergency pause.** `/admin/vault_state`, signed in as an admin, on a desktop with Phantom holding a seated VaultState signer. Phantom signs; the server sends. The panel names the state (`NOT SENT`, `SENT, UNCONFIRMED`, `SEND UNCLEAR`, `CONFIRMED`, `FAILED ON CHAIN`, `NEVER LANDED`, `STATUS UNREAD`) with the signature and the chain's error. The relay answers within 12 seconds whatever the RPC provider does, and works with the cache down. Detail: `docs/SOLANA.md`, "The operator's vault actions". The drill, step by step: `docs/operator-wallet-drill.md`.
- `/proof-of-reserves` shows "Balance unavailable": the SERVER read failed (the page reads through `SOLANA_RPC_URL`, not the browser). Grep the logs for `[proof-of-reserves] read failed` and check ErrorLog; the page retries on the next load after 15 seconds and names the last good read. It never shows a failed read as zero. Detail: `docs/SOLANA.md`, "Proof of reserves reads on the server".

**Timeout on RPC calls**
- Diagnosis: `Net::OpenTimeout` or `Net::ReadTimeout`. RPC node is slow or down.
- Fix: Try a different RPC endpoint. Check Solana network status at status.solana.com. The `solana_studio` gem falls back to the devnet public RPC when no URL is passed, but production never reaches that fallback: `Solana::Config` raises during eager load when `SOLANA_RPC_URL` is unset (OPSEC-012).

**Wrong network (mainnet vs devnet)**
- Diagnosis: Transactions fail with "account not found" or wrong program ID.
- Fix: Verify `SOLANA_NETWORK`, `SOLANA_RPC_URL`, `SOLANA_PROGRAM_ID`, and the committed IDL file agree. Devnet uses `EQGFJAcABtDb6VXtiijTjZ6cE2UqdvhnqJvoharJbpMJ`; mainnet uses `DaFv83yokwTz8msP9CzJ13eazSGk15NuUTxjkfzJzxMM`. Live deployment identity is canonical in `/Users/alex/projects/turf-vault/docs/CURRENT_DEPLOYMENT.md`. Run `bin/rails solana:preflight` or `bin/rails solana:health` before changing production config.

## Phantom Wallet Connection Issues

**Wallet auth fails silently**
- Diagnosis: `toggle_selection` is a JSON fetch -- guests get no redirect, just a silent failure. Check browser console for 401 responses.
- Fix: User must be logged in. Wallet auth flow: `/auth/solana/nonce` (GET) then `/auth/solana/verify` (POST with signed nonce). Verify the nonce endpoint returns JSON. Check that `SolanaAuthController` exists and routes are drawn.

**Balance shows $0 despite onchain funds**
- Diagnosis: `display_balance` calls `fetch_user_usdc` which reads the user's Phantom wallet ATA balance. Returns 0 if ATA does not exist or RPC fails.
- Fix: Check the user has a `solana_address` and `wallet_type: "phantom"`. Verify their ATA exists: `bin/rails runner "puts Solana::Config.client.get_token_account_balance('<user_ata>')"`. If ATA missing, user needs to receive USDC first (use `/faucet`).

## Contest Lifecycle Bugs

**Double grade (contest already settled)**
- Diagnosis: `Contest#grade!` called on an already-settled contest. Current code raises before regrading settled contests.
- Fix: Confirm `contest.settled?` and review `entries` before changing data. If a legacy or console path double-graded, use `Contest#reset!` to clear derived scoring fields and re-grade once. Check `entries` for duplicate `payout_cents` values.

**Stuck contest status**
- Diagnosis: Contest not visible or admin buttons not appearing. Current statuses are `pending`, `open`, and `settled`; locked is derived from `starts_at`, not stored as a status.
- Fix: Admin buttons are gated by `current_user.admin?`. Verify the user has `role: "admin"`. Check contest status and timing in console: `contest = Contest.find_by(slug: "<slug>"); [contest.status, contest.starts_at, contest.locked?]`. Manually transition only when appropriate: `contest.update!(status: "open")`.

**Payout calculation errors**
- Diagnosis: Payouts don't add up or ties split wrong.
- Fix: `grade!` ranks entries by score DESC, ties get same rank, payouts for tied ranks are averaged across spanned positions. Check `Entry` records: `Contest.find_by(slug: "<slug>").entries.order(rank: :asc).pluck(:slug, :score, :rank, :payout_cents)`.

## Balance Issues

**On-chain USDC balance not showing**
- All balances are on-chain USDC.
- Use `/wallet` sync button or check: `bin/rails runner "vault = Solana::Vault.new; puts vault.fetch_wallet_balances(User.find_by(slug: '<slug>').solana_address)"`.
- If ATA doesn't exist: `bin/rails runner "vault = Solana::Vault.new; vault.ensure_ata('<address>', mint: Solana::Config::USDC_MINT)"`.

## Geo-Blocking Not Working

**GeoIP lookup returns nil**
- Diagnosis: `geocoder` gem cannot resolve the IP. Localhost (`127.0.0.1`) always returns nil.
- Fix: GeoIP only works with real public IPs. In development, test with `Geocoder.search("<real_ip>")`, or set `DEV_GEO_STATE` to stand somewhere real on loopback. Check `Studio::GeoSetting` at `/admin/geo` (the engine's manager since studio-engine 0.57). Blocked regions are stored as tokens — `US-WA`, not `WA`, because "CA" is California and Canada; the page still shows the bare code. Full guide: the gem's `docs/GEO.md`.

## Tailwind Classes Not Compiling

**New utility class doesn't render**
- Diagnosis: Tailwind 4 compiles only the classes it finds, as whole literals, in the project's sources at build time (the engine's classes come from its own `@source` scan in `host.css`). A class assembled by interpolation (`bg-<%= tone %>-500`) is never found.
- Fix: Spell the class whole in source (a literal map, not interpolation). As a last resort for a genuinely data-driven class, add an `@source inline("...")` line to `app/assets/tailwind/application.css`. There is no `config/tailwind.config.js` and no safelist (studio-engine README, "Tailwind"). Inline `style="..."` still works for one-offs.

**`backdrop-blur`, `border-r-transparent` etc. missing**
- Diagnosis: Some Tailwind utilities aren't compiled by `tailwindcss-rails` if not referenced elsewhere.
- Fix: Use inline `style` instead. Example: `style="backdrop-filter: blur(8px)"` instead of `backdrop-blur`.

## Hold Button Not Working

**Button does nothing on click/hold**
- Diagnosis: Alpine.js guard expressions broken by ERB escaping. `<%= %>` inside `<script>` tags HTML-escapes `>` to `&gt;`, breaking JS silently.
- Fix: Use `<%== %>` (raw output) for any Ruby expressions inside `<script>` tags. Search for `<%=` inside `<script>` blocks and replace with `<%==`.

**Alpine.js Proxy infinite loop (Chart.js)**
- Diagnosis: Browser freezes or console shows stack overflow. Caused by storing a Chart.js instance as an Alpine reactive property.
- Fix: Never store Chart.js instances in Alpine `data()`. Use plain `var` globals outside Alpine scope (e.g. `var _fcChart = null;`).

## Theme Cache Stale

**Theme colors not updating**
- Diagnosis: `ThemeSetting` updated but page shows old colors. Cache key: `studio/theme/Turf Monster`.
- Fix: `bin/rails runner "Rails.cache.delete('studio/theme/Turf Monster')"`. Or hit "Regenerate Cache" at `/admin/theme`. TTL is 1 hour.

## Playwright E2E Test Failures

**Tests fail with wrong data**
- Diagnosis: E2E tests expect data from `e2e/seed.rb` (2 users, 1 contest, 6 matchups). If dev server is running, tests hit the dev database instead.
- Fix: Stop the dev server before running `npm test`. E2E config (`playwright.config.js`) starts its own server on port 3100. Alternatively, run `ruby e2e/seed.rb` against dev DB to align data.

**Stale seed data**
- Diagnosis: Seed is idempotent but if dev DB schema changed, seed may fail.
- Fix: `bin/rails db:migrate && ruby e2e/seed.rb`.

## Agent Chat Not Answering (/chat)

**The page says it can't reach Turf**
- Diagnosis: no `AGENT_CHAT_TOKEN`, the hub refused it, or the hub is down. The cause is in the log, and a failed send is an `ErrorLog` row.

**Your words show and no answer comes**
- Diagnosis: the hub stored the message as `held`. Only the owner role is answered on Turf's soul, and only with a verified email. Check `email_verified_at` on the row (`users:parked_role_audit`); a magic-link sign-in stamps it. docs/AGENT_CHAT.md.

**A take says voice isn't set up**
- Diagnosis: no `STUDIO_VOICE_OPENAI_API_KEY`. Nothing is broken; typing still works.

## Studio Engine Update Issues

**`bundle update studio-engine` fails**
- Diagnosis: Network or git auth issue.
- Fix: `git ls-remote https://github.com/amcritchie/studio-engine.git`. Clear cache: `rm -rf vendor/cache/studio-*`. Try `bundle update studio-engine --verbose`.

**Zeitwerk autoload conflict with SolanaStudio gem**
- Diagnosis: `Solana::Keypair` defined by the gem at boot. Zeitwerk won't autoload the app's reopening in `app/services/solana/keypair.rb`.
- Fix: The explicit require in `config/initializers/solana.rb` handles this. If the initializer is missing: create it with `require Rails.root.join("app/services/solana/keypair")`.

**Breaking engine change**
- Diagnosis: App crashes after `bundle update studio-engine`. New config option or renamed method.
- Fix: Check studio-engine commits: `cd /Users/alex/projects/studio-engine && git log --oneline -10`. Pin to a known-good tag if needed: `gem "studio-engine", git: "...", tag: "v0.X.Y"`.

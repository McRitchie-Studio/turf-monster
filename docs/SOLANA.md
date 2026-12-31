# Solana Integration

"DeFi mullet" — Web2 UX front, Solana settlement back. **Read paths** rescue-and-log (balance/seeds display falls back to 0 on RPC error). **Money-mutating paths** (create_contest, enter, settle) are TX-first — the on-chain transaction confirms *before* the DB row is promoted (create_contest does write a `pending` row first, as a write-ahead record, so a broadcast never lands with nothing pointing at it; it is promoted to `open` only after verification) — and fail closed: `Solana::Vault.ensure_program_id_live!` raises if `PROGRAM_ID` isn't on the RPC, and `Solana::Config.verify_idl!` refuses to boot/precompile in prod on IDL drift. The app does not transact against a missing or IDL-mismatched program.

## Architecture: self-custody (v0.16+)

There is **no pooled server vault balance**. USDC and USDT live in each user's **own ATA**:
- **Managed (web2) wallets** — Rails holds the user's Ed25519 secret, encrypted at rest, and server-signs on their behalf. Funds still sit in the user's ATA.
- **Phantom (web3) wallets** — true self-custody; the user signs in the browser.

Money movement is decoupled into two PDA families (both owned/authority = the `VaultState` PDA, neither is a pooled "vault balance"):
- **Entry fees** → per-currency **operator-revenue** ATA `[b"op_rev", mint]`. `enter_contest` SPL-transfers the fee from the user ATA into here.
- **Prize pools** → per-contest **prize-pool** ATA `[b"prize_pool", contest_id]`, pre-funded by the contest creator at `create_contest`. Settlement pays winners out of this.

The two are **decoupled**: entry fees are operator revenue and do **not** count toward the settlement cap. The only settlement constraint is `sum(payouts) <= contest.prize_pool`.

## Services (`app/services/solana/`)

Local (turf-monster) classes:
- `Solana::Config` — program ID, RPC URLs (server **and** browser — see below), mints, network, signer set, IDL pinning (`verify_idl!`), plus `redact_rpc_url` (the shared log/terminal redactor for endpoints that carry a provider key).
  - **`Solana::Config.client` is the only sanctioned way to build a server-side RPC client.** A bare `Solana::Client.new` lets the *gem* pick the endpoint — it falls back to `ENV.fetch("SOLANA_RPC_URL", <public devnet>)`, which **fails open** where `Solana::Config::RPC_URL` fails closed (OPSEC-012), and it sits outside the public/credentialed split and `redact_rpc_url`. A caller that genuinely needs its own endpoint passes `rpc_url:` sourced from `Solana::Config`. Enforced against the source tree by `test/services/solana/client_routed_through_config_test.rb` (the sibling of PR 390's `.erb` / `app/javascript` ban, which is blind to Ruby).
- `Solana::Keypair` — Ed25519 keygen, sign, base58, and encrypt/decrypt of managed-wallet secrets via a 256-bit key derived from the **`MANAGED_WALLET_ENCRYPTION_KEY`** env var (OPSEC-015; `secret_key_base[0,32]` is a legacy fallback only). During a key rotation, **`MANAGED_WALLET_ENCRYPTION_KEY_PREVIOUS`** also opens rows sealed under the retiring key — it never seals. See [Rotating the managed-wallet key](#rotating-the-managed-wallet-key-managed_wallet_encryption_key). `#inspect`/`#to_s` are redacted (OPSEC-021).
  - **`Keypair.admin` and credentials in TEST.** `RAILS_MASTER_KEY` is a GitHub **repository** secret; `SOLANA_ADMIN_KEY` was one too until 2026-10-24, when the throwaway CI key was deleted (`turf-ci-drops-admin-key-secret`), so CI now always takes the fallback below and no signing key lives in CI (`test/lib/ci_no_signing_key_secrets_test.rb` keeps it that way). Dependabot PRs run against the separate **Dependabot** secret store and cannot read repository secrets *by design*, so every dependency PR on this repo failed the Solana unit tests permanently — no rebase or re-run could clear it. The real defect was that unit tests which only *assemble* and *encrypt* demanded a production credential. Under **`Rails.env.test?` only**, `Keypair.admin` now falls back to a fixed non-secret keypair (`TEST_ADMIN_SEED`) and the legacy encryptor falls back to `TEST_SECRET_KEY_BASE`. **Outside test both remain a hard raise** — `Keypair.admin` is the Xan signer (1-of-3 on the vault multisig; fee payer for `create_contest` / `enter_contest` / `mint_entry_token`), and a signing path that silently substituted a throwaway key would be far worse than a red CI. `Rails.env` is the discriminator on purpose: a marker like `ENV["CI"]` can be set anywhere, including on a production dyno. Pinned by `test/services/solana/keypair_admin_fallback_test.rb`, which asserts the raise still fires in `production`, `development`, and `staging`.
- `Solana::Vault` — high-level builders + senders for the current TurfVault instruction surface (see table below). Managed-wallet paths sign server-side; Phantom paths build partial transactions for browser/user signatures plus server cosign where required. `sync_balance` surfaces the user's USDC ATA balance (back-compat `:balance` key) + decodes `seeds` from the `UserAccount` PDA; `fetch_wallet_balances` reads USDC/USDT ATAs; `ensure_program_id_live!` guards stale env.
- `Solana::TxVerifier` — fetches a confirmed TX and asserts it touches `PROGRAM_ID` with the expected Anchor discriminator + signer + writable PDA (OPSEC-010). Defeats "submit any successful signature."
- `Solana::ErrorInterpreter` — maps on-chain error codes into the JS eligibility-blocker `{reason, mode, data}` shape. Friendly mappings include the v0.15.1 username codes `6020`/`6021`/`6022` (UsernameReserved / UsernameInvalidChars / UsernameTooShort) and `6027` EntryFeeNotSet (entering with a currency the contest's `entry_fee_by_currency` never funded); `app/javascript/solana_errors.js` (`parseSolanaError`) mirrors the same codes client-side.
- `Solana::Reconciler` — compares **on-chain contest state** (entry counts, slot-0 `entry_fees`) and per-user on-chain account presence against the DB; writes discrepancies to `ErrorLog` only. **No** Slack/Discord webhook. The scheduled cron was **removed 2026-05-19 (OPSEC-040)** — run ad-hoc via the rake tasks below.
- `Solana::ClientLogger` — prepended onto the RPC client to write `OutboundRequest` audit rows.

Money-path reconcilers live outside `solana/` but read the chain the same way. All three are **read-only on chain** — they resolve an ambiguous Rails row against what the chain already says, and none of them signs, broadcasts, transfers or mints:
- `Contests::PendingReconciler` — stranded `pending` **Contest** rows (a crash between `#finalize`'s write-ahead save and its promote). Promote / delete / flag, keyed on whether the derived Contest PDA exists. See the contest-creation section below.
- `Entries::OnchainReconciler` — `cart` **Entry** rows whose on-chain consume already settled (the 2026-06-08 incident, entry #133). Rooted in Contest rows, which is why it could never reach a contest-level strand.
- `Deposits::OnchainReconciler` — stranded `pending` **TransactionLog** deposit rows (die-after-claim in `StripeDepositJob`). Confirms the recorded signature; never re-transfers.

RPC + serialization primitives come from the **`solana-studio` gem** (`~> 0.5.3`, per `Gemfile`), not local: `Solana::Client` (JSON-RPC over Net::HTTP, retry/blockhash logic), `Solana::Borsh`, `Solana::Transaction` (builder, `find_pda`, `anchor_discriminator`, partial signing), `Solana::SplToken`.

## Anchor Program (`turf-vault/`)

Separate project at `/Users/alex/projects/turf-vault/`. Current deployment identity is canonical in `turf-vault/docs/CURRENT_DEPLOYMENT.md`; do not copy stale program IDs or signer keys from old launch notes.

- Devnet program ID: `EQGFJAcABtDb6VXtiijTjZ6cE2UqdvhnqJvoharJbpMJ`
- Mainnet program ID: `DaFv83yokwTz8msP9CzJ13eazSGk15NuUTxjkfzJzxMM`
- The two are DIFFERENT programs, and the admin deployment-state card (`app/views/contract/_section_admin_state.html.erb`) must say so. Its Program ID caption read "Same on devnet + mainnet builds" from the page's first commit until card-claims-program-invariance; it now names the cluster this build runs on, off the same `Solana::Config::NETWORK` read the Upgrade authority caption uses. Guarded by a RENDERED assertion in `test/views/contract_program_id_caption_test.rb`, which drives the real page under both cluster configurations and requires the two captions to differ — a source grep would pass on a card that stopped emitting the caption at all.
- Superseded/orphaned devnet programs include `Dx8uGU5w7B9NytDSsW4kseGZuqdVVRq1KY1mGXN2GaCT` and `7Hy8GmJWPMdt6bx3VG4BLFnpNX9TBwkPt87W6bkHgr2J`; never use them for live verification.
- `VaultState` PDA `[b"vault"]` is a **zero-copy singleton** (~1515 bytes) holding the signer set, threshold, `paused` flag, the pinned `payout_mint` (USDC), the pinned `treasury_authority` (Squads vault PDA), and the 16-slot `accepted_currencies` registry. It holds **no pooled token balance**. Rails decodes it via hardcoded byte offsets in `vault.rb#read_vault_state`.
- IDL: committed at `config/turf_vault.v026.idl.json` for devnet and `config/turf_vault.mainnet.v026.idl.json` for mainnet, SHA256-pinned via `EXPECTED_IDL_HASH` (`Solana::Config.verify_idl!`). Current source-tree hashes: devnet `f11446facec1043cb15b169929aaff3da9e955e05f3c462e86c7b584706246e9`; mainnet `b9b522635894a42f5434f1faa1cd126d146f3042ae2c233acd1dd76a300f7152`. Live Heroku truth is the configured `EXPECTED_IDL_HASH` allow-list; a committed IDL can be staged before a mainnet upgrade is accepted.
- USDC Mint (devnet test): `222Dcu2RgAXE3T8A4mGSG3kQyXaNjqePx7vva1RdWBN9` — registry **slot 0** (= `payout_mint`, the immutable settlement currency).
- USDT Mint (devnet test): `9mxkN8KaVA8FFgDE2LEsn2UbYLPG8Xg9bf4V9MYYi8Ne` — registry **slot 1**. (Mainnet builds pin Circle USDC `EPjFWdd5…Dt1v` + Tether USDT `Es9vMFr…wNYB`.) All amounts are `u64` at 6 decimals (1 USDC = 1_000_000). Money units: Rails holds integer cents; the chain holds integer base units; one cent is 10_000 base units (`Solana::Config::BASE_UNITS_PER_CENT`). Every amount that goes to the chain, or is compared with it, is converted by `Solana::Config.cents_to_base_units`, which takes only an Integer. Display reads base units back with `Solana::Config.base_units_to_dollars`, an exact BigDecimal. A dollar amount a person types becomes cents through `Cents.from_dollars` (BigDecimal, floored). No Float touches a chain amount: `cents / 100.0 * 10**6` truncated one unit short for about one cent value in fifty (201 cents gave 2_009_999). `test/services/solana/money_integer_guard_test.rb` fails on new float money math outside the pinned display lines.

### Instructions (22)

| Instruction | Auth | What it does |
|---|---|---|
| `initialize` | `INIT_AUTHORITY` (mainnet); any signer on dev | One-time singleton setup: create `VaultState`, pin `payout_mint`=USDC + `treasury_authority`, register USDC (slot 0) + USDT (slot 1), init their `op_rev` ATAs, lock in `signers[3]` + `threshold`. |
| `update_signers` | **2-of-3** | Rotate vault signer pubkeys in place; threshold remains pinned at 2; signer-continuity guard prevents bricking governance. |
| `register_currency` | **2-of-3** | Add a mint to the next free `accepted_currencies` slot + init its `op_rev` ATA. Rejects duplicates / full registry. |
| `deactivate_currency` | **2-of-3** | Flip a slot `active=0` (slot/`op_rev` never reclaimed → `currency_idx` stable). |
| `pause` | **2-of-3** | Set `paused=1` → blocks **only** `enter_contest{,_with_token}` (everything else stays callable). |
| `unpause` | **2-of-3** | Set `paused=0`. No auto-unpause. |
| `create_user_account` | permissionless payer | Allocate `UserAccount` `[b"user", wallet]` with an on-chain-validated `username` (the wallet is *not* a signer → operator-funded onboarding). |
| `set_username` | **user-signed** | Overwrite the caller's username (re-runs `validate_username`; uniqueness/homoglyph checks stay off-chain). |
| `admin_create_user_account` | permissionless payer + **1-of-3** | Create a user account with a reserved-prefix waiver for operator-owned names; charset and minimum length still enforced. |
| `admin_set_username` | **user-signed** + **1-of-3** | Set a reserved-prefix username with owner consent plus vault-signer authorization; charset and minimum length still enforced. |
| `create_season` | **1-of-3** | Create `Season` `[b"season", id]` with an immutable per-entry `seed_schedule [u64;5]`. |
| `create_contest` | **1-of-3** payer + **creator** | Init `Contest` + `prize_pool` ATA and SPL-transfer the creator's USDC into the pool. `sum(payout_amounts) == prize_pool`. Operator-funded contests use the admin for both slots. |
| `set_contest_lock_time` | **1-of-3** | Set/clear `lock_timestamp` (v0.17 derived lock; `0`=no lock). Rejected once settled/cancelled or past `conclusion_timestamp`. **Rails signs this with the operator's Phantom, not the bot** — see the note below. |
| `set_contest_conclusion_time` | **1-of-3** | Set/clear `conclusion_timestamp` (v0.18); once chain time passes it, the lock time is final. **Phantom-signed from Rails**, same note. |
| `enter_contest` | **user-signed** + **1-of-3** payer | Paid entry: SPL-transfer fee user-ATA → `op_rev` ATA, init `ContestEntry`, award seeds, bump `entry_fees`/`current_entries`. One path serves Phantom (user signs) + managed (server signs both slots). |
| `enter_contest_with_token` | **user-signed** + **1-of-3** payer | Token-funded entry: consume an `EntryTokenAccount` (no SPL transfer), award seeds. `currency_idx = 255` sentinel; does **not** bump `entry_fees` (intentional v1 gap). |
| `mint_entry_token` | **1-of-3** | Mint a pre-purchased free-entry voucher `[b"entry_token", sha256(source_ref)]` (`source`: operator/Stripe/MoonPay). Not pause-gated. |
| `burn_entry_token` | **1-of-3** | Void an unspent voucher (operator claw-back); the holder does **not** sign. Not pause-gated. TOMBSTONE, not close: the account survives with `consumed = true` and `BURNED_FLAG` (`0x80`) raised in the spare high bit of `source`, so the on-chain token COUNT Rails reads as owed is unchanged and nothing re-mints it. No layout change — `EntryTokenAccount` stays 124 bytes. Rejects a double burn and a token already spent. **In source, not yet on mainnet** — absent from **both** pinned IDLs (`config/turf_vault.idl.json` and `config/turf_vault.mainnet.idl.json` each carry 22 instructions and no `burn_entry_token`) until the next Squads upgrade re-pins them. |
| `grant_seeds` | **1-of-3** | Credit quest/referral seeds to a user's `UserAccount`; idempotent per `(wallet, kind, invitee)` guard PDA. |
| `settle_contest` | **2-of-3** | Grade: per-winner SPL-transfer `prize_pool` → winner ATA (PDA-signed), update entry/user stats. `remaining_accounts` = triples `[user_account, entry, winner_ata]`. Cap = `sum(payouts) <= prize_pool`. |
| `cancel_contest` | **2-of-3** | Refund the full live `prize_pool` balance → creator ATA; status→Cancelled (entry fees stay operator revenue). |
| `close_contest` | **1-of-3** | Reclaim rent on a Settled/Cancelled contest: dust-sweep `prize_pool`→`op_rev` USDC, close both PDAs. |
| `sweep_operator_revenue` | **2-of-3** | Drain an `op_rev` ATA → treasury ATA (enforces `treasury_ata.owner == treasury_authority`). |

### Accounts / PDAs

| Account | Seeds | Purpose |
|---|---|---|
| `VaultState` | `[b"vault"]` (singleton) | Zero-copy: `signers[3]`, `threshold`, `paused`, `payout_mint`, `treasury_authority`, `accepted_currencies[16]`. No funds. |
| `AcceptedCurrency` | inline (1 of 16 slots in `VaultState`) | `{mint, op_rev_ata, kind, active}`. Slot 0=USDC, 1=USDT. |
| `UserAccount` | `[b"user", wallet]` | 133 B. `username` (on-chain master), `seeds`, stat counters (`entries`/`wins`/`cashes`/`total_won`). **No balance fields** (v0.16). |
| `Contest` | `[b"contest", contest_id]` (`contest_id = SHA256(Rails slug)`) | `prize_pool`, `entry_fee_by_currency[16]`, `entry_fees[16]` (revenue tally), `max_entries`/`current_entries`, `status`, `payout_amounts`, `lock_timestamp` (v0.17), `conclusion_timestamp` (v0.18). INIT_SPACE unchanged v0.16→v0.18 (timestamps carved from `_reserved`). |
| `ContestEntry` | `[b"entry", contest_id, wallet, entry_num u32 LE]` | `status` (Active→Won/Lost), `rank`, `payout`, `currency_idx` (`255` = token-funded). Up to 3 per user (Rails cap). |
| `EntryTokenAccount` | `[b"entry_token", sha256(source_ref)]` | Pre-purchased free-entry voucher. `source` (0=operator/1=Stripe/2=MoonPay), `source_ref_hash`, `consumed`. Discover via `getProgramAccounts` by owner. |
| `Season` | `[b"season", season_id u32 LE]` | Immutable `seed_schedule [u64;5]` (entry N → `seed_schedule[min(N,4)]`). |
| `prize_pool` ATA | `[b"prize_pool", contest_id]` (authority = `VaultState`) | Per-contest USDC prize pool; funded at create, paid at settle, refunded at cancel. |
| `op_rev` ATA | `[b"op_rev", mint]` (authority = `VaultState`) | Per-currency operator revenue; entry fees land here, swept to treasury. |

### Two-level multisig auth

- **1-of-3 vault signer** (`vault_state.is_signer(key)`) — routine ops: `create_contest` (payer), `set_contest_lock_time`, `set_contest_conclusion_time`, `close_contest`, `mint_entry_token`, `burn_entry_token`, `create_season`, `grant_seeds`, admin username reserved-prefix waivers, and the **payer** slot of `enter_contest{,_with_token}`. Driven by the always-online Xan server key.
  - **The two contest time-setters are 1-of-3 ON CHAIN but Phantom-signed FROM RAILS.** The program escalates to 2-of-3 only once a deadline has PASSED, so a single key can still EXTEND a window that has not shut — push a 1pm lock to 4pm at 12:59, then enter at 3pm with results known. Rather than wait for the program's upgrade window, the app moved the operator route off the server key: `ContestsController#prepare_lock_time`/`#prepare_conclusion_time` build a TX the admin's own Phantom signs (bot = fee payer only), and `#lock`/`#update` REFUSE an on-chain contest. `Solana::Vault#set_contest_lock_time`/`#set_contest_conclusion_time` survive for the unattended QA rehearsal lane, which has no wallet to prompt; they retire when devnet's five-signer set gives three slots to agent-owned keys.
    - **The Phantom route carries the whole capability, not just the quick buttons.** `#prepare_lock_time` takes EITHER `in_seconds` (relative, clamped `0..3600` — the "Lock now" / "Lock in 60s" buttons) OR `lock_timestamp` (absolute Unix seconds, unclamped — an NFL flex reschedule days out). `lock_timestamp: 0` CLEARS the lock, the program's own contract, and `#confirm_lock_time` mirrors that as a nil `starts_at`. Both shapes had to exist before the server-signed path could be retired: it sent an unclamped absolute value and used `0` to re-open entries, so a relative-only Phantom endpoint would have removed operator capability rather than relocating it.
    - **Phantom signs; the SERVER broadcasts** (server-broadcasts-contest-lock, 2026-10-03). Both time-setters build Phantom-first through `Cosign::Builder` (house fee-payer slot left EMPTY), and `lock_contest.js` POSTs the signed wire as `signed_tx` to `#confirm_lock_time` / `#confirm_conclusion_time`. The server judges it against `Vault#contest_time_expectation` — REBUILT from the contest slug, the posted timestamp and the session's wallet, so another contest, another time, another instruction or another signer is a `WireRejected` before the house key is touched — then `Vault#cosign_and_broadcast_contest_time` (the gem's `Cosign::Completer`, the entry/create rail) house-signs, simulates, sends over the credentialed RPC and waits for `confirmed`; `TxVerifier` checks what landed before the DB mirrors it. The browser used to broadcast itself, and on mainnet (no `SOLANA_PUBLIC_RPC_URL`) that reached the free public RPC and died as `403 Access forbidden` — the defect `cosign.js` fixed on 2026-09-05. A bare `tx_signature` is still accepted for a page loaded before the deploy or an out-of-band broadcast, and is verified the same way.
    - **An on-chain contest's edit form does not carry its lock.** `contests/edit.html.erb` omits `contest[starts_at]` entirely for a verified contest and renders Phantom "Set lock time" / "Clear lock" controls instead. This is load-bearing, not cosmetic: `contest_lock_picker`'s `sync()` truncates seconds and `init()` writes on page load, so a hidden field there resubmitted a slightly-earlier deadline on a plain rename and `#update` refused it as a lock move.
  - **`burn_entry_token` is the only 1-of-3 op that destroys user property**, and it is irreversible: nothing in the program clears `BURNED_FLAG`, and the surviving tombstone PDA makes a re-mint on the same `source_ref` collide on `init`. `pause` does not gate it. A leaked Xan key can therefore void every unspent voucher on the platform — see `turf-vault/docs/KEY_ROTATION.md` §"Threat-model note".
- **2-of-3 multisig** (`vault_state.validate_multisig(admin, cosigner)`, distinct signers) — treasury/governance ops: `settle_contest`, `cancel_contest`, `register_currency`, `deactivate_currency`, `sweep_operator_revenue`, `pause`, `unpause`, `update_signers`.
- **User signature** required for `set_username` and the **user** slot of `enter_contest{,_with_token}` (the user must consent to spending from / consuming their own funds — OPSEC-004).
- `create_user_account` is permissionless (payer only); `initialize` is gated to `INIT_AUTHORITY` on mainnet builds.

Signers (`VaultState` slots) on **mainnet**, read 2026-10-14 at 11:10 MDT by turf-vault `scripts/check-signer-slots.js --cluster mainnet`, after the rotation: slot 0 governance key v2 (`solana.turf.governance.v2`) `3LTLPG1s952sdNatZWtnfM7r9F3ivWSnPSqfhQLBepJ9`; slot 1 Mr. McRitchie, Phantom account 1 (= `INIT_AUTHORITY`) `7ZDJp7FUHhuceAqcW9CHe81hCiaMTjgWAXfprBM59Tcr`; slot 2 production server key (`solana.turf.server`, `SOLANA_ADMIN_KEY` since 2026-10-14) `4S39sKHHPV8GPjUif9noN9gdsAFGs9WASuGxs7B9s5CY`; slot 3 Mr. McRitchie, Phantom account 2 `9gACbzsCLmkYF9Yx1EBGmwMvvyfuTquJ6qs8QsoQvHXf`; slot 4 Mr. McRitchie, second wallet `3Qj4v9qjhXgkru6zCRCErRVhy8Q6qU3NrNpvpXLTZboA`.
- That rotation retired Xan (`8K81w4e6…`, the previous server key) and Mason (`CytJS23p…`).
- Devnet is a different set, read 2026-10-24 after Mack's key rotation: `2eGs`, `8UwJ` (Mack), `BVQH`, slots 4 and 5 empty. `9gAC` and `3Qj4` left devnet on 2026-10-15, and Mack's old key `foUu`, whose secret leaked through this public repo, left on 2026-10-24 (`docs/qa-signing-key-rotation.md`).
- turf-monster-qa's config names exactly that set since release v304 (2026-10-24, `turf-devnet-config-truth`): `SOLANA_MULTISIG_SIGNERS` = `2eGs`, `8UwJ`, `BVQH`, and `SOLANA_MULTISIG_COSIGNER` = `8UwJ` (Mack). The list is the fallback when the chain cannot be read (`CosignPlan.signer_set` reads VaultState on v0.26). The cosigner is NOT a fallback: it is the default named cosigner of a queued settle without the platform signature (`Solana::PlatformCosign.build_settle`) and of the admin rebuild and treasury forms. It cannot be unset, because `Solana::Config` then defaults it to `7ZDJ`, which devnet does not seat; and it is not `BVQH`, because `Solana::PlatformCosigner.refusal_for` refuses any platform cosigner equal to `MULTISIG_COSIGNER`, and `BVQH` is QA's filed platform cosigner. Rollback: `heroku rollback v303 --app turf-monster-qa`.
- **The devnet signal is the `contest-rehearsal` gauntlet**, run per release against QA (`docs/qa-contest-rehearsal.md`). No CI workflow runs the `@devnet` Playwright specs: Devnet Nightly skipped 161 of its 162 runs (it needed the repo variable `DEVNET_NIGHTLY_ENABLED` plus the secrets `SOLANA_BOT_KEY` and `MACK_DEVNET_KEY`), nothing read its output, and it was deleted on 2026-10-24. The specs run by hand (`e2e/DEVNET_RUNBOOK.md`).
- The filed copies live in `config/mainnet_vault_signers.yml`, `config/solana_signers.yml` and `config/signer_roster.yml`.

### turf-vault v0.26 — governance-as-data

Both clusters run v0.26 since 2026-10-12 (`turf-vault/docs/CURRENT_DEPLOYMENT.md`
holds each program's SHA256; both matched the chain on 2026-11-01). It rewrites
the auth model: up to five signer slots, per-action signature thresholds stored
in a `GovernanceConfig` PDA rather than baked into the instruction shape, a
per-window cap on free-entry minting, and an on-chain username registry.

**Every vault-authorized instruction carries a `governance` account**, plus
`treasury` on `close_contest`, `window_index` + `mint_window` on
`mint_entry_token`, `invitee_user_account` on `grant_seeds`, and
`username_record` on the two username paths. Anchor account lists are
POSITIONAL, so a wire of any other shape is rejected.

#### One shape, one IDL per cluster

The app carried both v0.25 and v0.26 through the upgrade, picked by
`SOLANA_VAULT_GOVERNANCE`. The v0.25 shape was retired on 2026-11-01, by Mr.
McRitchie's ruling: **rolling the program back to v0.25 is now a code revert
deploy** (restore the v0.25 IDLs and branches from git) plus the program rollback
in `CURRENT_DEPLOYMENT.md`. No config var does it.

| `SOLANA_NETWORK` | IDL |
|---|---|
| `mainnet-beta` | `config/turf_vault.mainnet.v026.idl.json` |
| anything else | `config/turf_vault.v026.idl.json` |

`SOLANA_VAULT_GOVERNANCE` no longer selects anything:

| value | boot |
|---|---|
| unset, `on`, `1`, `true`, `yes`, `enabled` | boots |
| `off`, `0`, `false`, `no`, `disabled` | **refuses**: it expects a shape this slug does not speak |
| present but anything else, **including empty** | **refuses to boot**, naming the variable |

`lib/solana/idl_selection.rb` owns the rule: `Solana::Config` applies it to ENV at
boot, `bin/deploy` to the target's config vars. **`Solana::Config.verify_governance_alignment!`
refuses a boot on an IDL that does not declare `init_governance`**, and is
deliberately NOT covered by `BYPASS_IDL_CHECK`: that hatch exists for hash SKEW,
where the shape is right and only the pin is stale.

#### The version string is not the discriminator

The v0.26 IDLs read `metadata.version` `0.26.0`, but the first v0.26 build
shipped still reading `0.25.0`, so the string is a label, not a shape. `Solana::Config.idl_declares_governance?` probes
STRUCTURALLY, for an `init_governance` instruction, which exists only in v0.26
and which nobody hand-maintains. Do not reintroduce a version-string check.

#### IDL hashes — re-pinned from the BUILT IDL

Built offline with the pinned toolchain (Rust 1.89.0, `anchor-cli 0.32.1`) at
turf-vault `origin/main` `8a9fa715` (crate `0.26.0`), in a detached scratch
worktree:

```bash
anchor idl build -o config/turf_vault.v026.idl.json
anchor idl build -o config/turf_vault.mainnet.v026.idl.json -- --features mainnet
```

Never `anchor idl fetch` — a Squads deploy does not update the on-chain IDL, so a
fetch returns the OLD one and the pin would certify the wrong shape.

| file | SHA256 |
|---|---|
| `config/turf_vault.v026.idl.json` (devnet) | `2d9f71517600221859029d0ddb9b7e5d126f8d5cc5a4cf1b4bd5d9392c6ab2c0` |
| `config/turf_vault.mainnet.v026.idl.json` (mainnet) | `1499f4cf9fd6f161e227965d1ca357a8a919c9f031928573e6607a9d71889f4e` |

Error codes span **6000-6067** (68 variants, up from 45; 6067 is `VaultPdaNotAWallet`), and three new account
types appear: `GovernanceConfig`, `MintWindow`, `UsernameRecord`. The instruction
count goes 22 -> 28: eight added, and `admin_create_user_account` +
`admin_set_username` **DELETED** (not deprecated — Rails never called either, and
`test/services/solana/vault_account_layout_test.rb` keeps it that way).

#### v0.26 signature thresholds

Thresholds are DATA (`GovernanceConfig`), retunable by one `set_action_threshold`
transaction, some with immovable floors. What changes for Rails:

| action | v0.25 | v0.26 | Rails supplies | consequence |
|---|---|---|---|---|
| `create_season` | 1 | **3** | admin + 2 in `remaining_accounts` | admin UI cannot create a season alone |
| `close_contest` | 1 | **2** | admin + 1 | the admin "Reclaim rent" button queues a Treasury cosign (one Phantom signature) instead of closing server-signed |
| `set_contest_lock_time` / `..._conclusion_time` | 1 | **2** (3 to re-open/amend) | admin + 1 | operator (Phantom-first): Phantom as `admin`, the SERVER key in the named `cosigner` slot (it is the fee payer, so still one Phantom prompt); re-open/amend are refused in Rails. QA rehearsal: a seated agent key. `contests:nfl_sunday_lock`: `SOLANA_COSIGNER_KEYS` |
| `burn_entry_token` | (never deployed) | **3** | admin + 2 | operator claw-back needs three |
| `settle_contest` · `cancel_contest` · `sweep_operator_revenue` | 2 | **3** | admin + cosigner + 1 | the settle cosign flow needs a third wallet; with the platform cosigner the server signs admin and cosigner and the operator's one wallet is the third ("The platform's second signature") |
| `register_currency` · `deactivate_currency` · `unpause` | 2 | **3** | admin + cosigner + 1 | |
| `pause` | 2 | **2** | unchanged | the brake stays cheapest, by design |
| `mint_entry_token` within the day's cap | 1 | **1** | unchanged | Stripe fulfilment untouched |
| `mint_entry_token` above the cap (250/day) | — | **3** | admin + 2 | a mint spike asks for three humans |
| `grant_seeds` · `create_contest` · `enter_contest{,_with_token}` | 1 | **1** | unchanged | the player-facing paths are untouched |

**Rails reads the numbers from the chain.**
`Solana::Vault#required_signatures` applies `GovernanceConfig::threshold_for` to
the stored table (`cached_governance`, one minute), so a retune reaches the
unattended builders without a deploy. An unreadable account falls back to the
defaults above, which fail closed if wrong. The re-open and amend branches are
picked from the contest ACCOUNT (`Vault#contest_time_action`), never the row.
The operator cosign paths (`Solana::CosignPlan`) read the
same stored table (one read per plan) and judge cosigner membership against
VaultState's seated slots, all five on v0.26, falling back to the defaults and
`SOLANA_MULTISIG_SIGNERS` when the chain cannot be read.

**The operator lock and conclusion (v0.26).** `Vault#contest_time_instruction`
names the server key in the `cosigner` slot when the chain's threshold for the
action the contest's state selects is 2, `None` when it is 1, and raises
`ThresholdUnreachableError` at 3 (re-open a passed lock, amend a set
conclusion), because one Phantom prompt plus the server is two signatures.
`cosigner: None` with no remaining accounts is what the program refused with
6046.

**`contests:nfl_sunday_lock` on v0.26** needs a second vault signature beyond
the admin key (the signer console on `/admin/authorities` reads the same keys; see
there): it signs with every key in `SOLANA_COSIGNER_KEYS`
(comma-separated base58 secrets, `Solana::Keypair.cosigners`), a window-only
config var Steffon sets for the run and unsets after. The dry run prints how
many signatures each move needs and how many the run holds. Without it, move
the contest with the Phantom lock picker.

**Proving it lands.** `bin/v026-local-validator-proof --so <turf_vault.so>`
boots `solana-test-validator` with a v0.26 build at the devnet program id and
runs `test/integration/turf_vault_v026_local_validator_test.rb` (skipped
everywhere else): the operator lock and conclusion, the nfl_sunday_lock lock
and a CosignPlan-sized cancel after an on-chain retune all land, and the
pre-fix lock shape is refused 6046 by the same program.

**The QA rehearsal on v0.26.** The dyno holds one vault key. For lock, close
and the agent settle, each remote script first answers what the chain needs
(`Vault#unattended_cosign_request`); the driver picks seated agent keys it
files (`Driver::VAULT_AGENTS`), asks for a server-signed wire with their slots
(`build_agent_cosigned_contest_time`, `build_close_contest`,
`build_settle_contest`), and signs locally. Too few seated agents stops the step
by name with nothing sent.

**Extra signatures ride as LEADING `remaining_accounts`** — for this raw client,
metas appended after the named list, each `is_signer: true`.
`instructions::governance::authorize` takes exactly `threshold - named.count` of
them. For `settle_contest` they come BEFORE the winner triples.

Rails REFUSES locally rather than broadcasting a doomed transaction: a
server-signed path that cannot reach its threshold raises
`Solana::Vault::ThresholdUnreachableError`, naming the action, the numbers and
the remedy. The on-chain alternative is `InsufficientSigners` (6046) after the
fee is already spent.

That guard counts **distinct** keys across the instruction's named slots plus
the extras it was handed, because `VaultState::validate_threshold` counts
distinct members and rejects a repeat outright (`DuplicateSigner`) — the same
keypair signing twice is one signature. `settle_contest` is the one builder with
two named slots (admin **and** cosigner), and it is also the one whose "no
cosigner" spelling puts the admin key in both; a list that is two keys but one
key is refused here rather than on chain.

#### Collecting the third signature — one session, two Phantom approvals

This is the flow without the platform cosigner, and for every row the platform
does not sign. With it, a settle asks for one Phantom approval (next section).

The six raised OPERATOR paths (`settle_contest`, `cancel_contest`,
`sweep_operator_revenue`, `register_currency`, `deactivate_currency`, `unpause`)
are cosigned in the browser, not by the server, so the threshold rise lands as a
UI problem: the server contributes ONE signature (the admin key, patched into
its slot by `Transaction.cosign_wire` after the fact) and the browser must now
come back with TWO instead of one.

**The flow.** The operator picks the second wallet on the page BEFORE clicking —
the extra signer slots are part of the message and cannot be added once the
first wallet has signed. The picker lists his own wallets first, in
`config/signer_roster.yml` `priority` order (7ZDJ, 3Qj4, 9gAC), and preselects
the highest-priority one still free; agent-held keys (3LTL) follow, labelled
"agent key", and stay selectable (3LTL is his break-glass copy) but are never
preselected. With none of his wallets
free it opens on an unchosen placeholder. Any seated key may fill any extra slot:
turf-vault's `validate_threshold` checks membership and distinctness, never slot
position. (Before 2026-10-15 the list ran in slot order and selected nothing, so
ptx-437 opened on 3LTL, the agent key in slot 0.) `#rebuild` reserves them (`extra_cosigners:`) and
returns the plan with the bytes. `cosign_signatures.js` then collects one
signature per wallet in slot order, waiting between them while the operator
switches accounts in Phantom, and merges them onto one transaction.

**Phantom is never trusted to preserve a signature it did not make.** Each
wallet signs a FRESH decode of the same bytes; only its own 64 bytes are
extracted, and the signatures are merged with `addSignature`. Phantom's
sign-only method is documented legacy with an unpinned return shape — turf-vault's
own operator console (`docs/vault-console.html`) declined to claim a multi-wallet
collection flow for exactly that reason — so nothing here depends on what it
does with a partially-signed transaction it is handed.

**Why ONE SESSION and not a half-signed row handed between sessions.** A
multi-session collection needs a transaction that does not expire, which means a
durable nonce. A nonce transaction is only recognized when
`advanceNonceAccount` is instruction 0, and Phantom injects Lighthouse guard
instructions into a wire it sees UNSIGNED; when one lands ahead of the
advance, validators read the nonce value as an unknown blockhash and reject at
preflight. (Corrected 2026-10-14: Phantom leaves a server-PRE-SIGNED wire
alone. The signer console relies on that; see "Evicting a signer" below. These
six paths have not been moved onto a nonce.) That is the 2026-06-11 mainnet incident recorded in
`Solana::Vault#build_enter_contest`, and it is why `#simulate_and_broadcast`
says the same thing.

So these six stay on a fresh recent blockhash, minted at click time, and the
collection window is the ordinary ~60-90s. **No extra nonce accounts are needed
— and the single production nonce must NOT be extended to these paths.** It
serves no caller today: its last one, `build_create_contest`'s `admin_signs:
true` branch, left the creator's slot for Phantom and was moved to a fresh
blockhash when `prepare_onchain_contest` was retired (2026-10-07). Settlement
does not use it either: the nonce-anchored settle has its own account per
cluster (`config/settle_nonce.yml`, "Durable-nonce settlement" below).

> A note for whoever reads this next: the comment in `#build_enter_contest` used
> to end "the durable nonce remains for OPERATOR flows … where a slow human
> cosign is the actual problem." **That was never true of the code** — no builder
> reached through `build_partial_signed` has ever passed `durable_nonce:` — and
> it is the sentence that made a multi-session design look available. It has been
> corrected in place.

**If two approvals inside 90 seconds proves impractical in practice**, the fix is
NOT more nonce accounts. It is either an out-of-band ceremony for the rarest of
the six, or solving the Lighthouse ix-0 ordering problem first — a wallet-behaviour
investigation, not a Rails change.

#### The platform's second signature — the operator signs once

Mr. McRitchie ruled on 2026-10-24, after being asked for two Phantom signatures
on one settle: "You need two signatures? We should have it so you can do two
signatures and I'm only important if you need a third." So on a mainnet
VaultState action the app's server key (`4S39…`, `SOLANA_ADMIN_KEY`) and the
agent cosigner (`3LTL…`, 1Password `solana.turf.governance.v2`) supply two
signatures, and his wallet (7ZDJ, 3Qj4 or 9gAC) is always the third and final.

- **The key.** `SOLANA_PLATFORM_COSIGNER_KEY` holds the agent cosigner's secret
  (base58, `SOLANA_ADMIN_KEY`'s format). `Solana::PlatformCosigner` loads it and
  refuses any key that derives to one of his wallets (the roster's `holder:
  alex` and the config defaults that name his Phantom), to the server's own key,
  or to anything but the filed address: `3LTL…` on mainnet, the devnet
  governance key `BVQH…` (`solana.turf.governance.devnet`) on QA. Deployed apps
  log one `[platform-cosigner]` line at boot beside `[signer-isolation]`. It
  never raises: absent or refused, the app keeps the two-wallet flow above and
  the Treasury page says why. The name is deliberately not
  `SOLANA_COSIGNER_KEYS`, which is a window variable the lock rake reads.
- **Settles, automatically.** `Contest#settle_onchain!` builds through
  `Solana::PlatformCosign.build_settle`: the platform cosigner takes the named
  `cosigner` slot, his highest-priority seated wallet takes the one extra slot,
  and the server signs the admin and cosigner slots. Every Co-sign rebuild does
  the same (`Admin::PendingTransactionsController#rebuild`), records the signer
  on the row (`metadata.platform_cosigner`) and returns `signer_queue` with his
  wallet alone. The page reads "One signature needed: Alex, from 7ZDJ, 3Qj4 or
  9gAC", lists his wallets (7ZDJ included, since the named slot is no longer
  his) and Phantom prompts once.
- **The other three-signature actions, on request.** Cancel, sweep, register,
  and deactivate (never unpause) take the platform's signature only when the operator
  ticks "Platform signs too" on that row; `update_signers` only when he ticks
  it on the signer console, which adds the cosigner to the planner's
  server-held set (the planner still leaves the last signature to his wallet).
- **Two-signature actions, on a click.** `close_contest` can be completed by the
  server and the platform cosigner alone with "Complete with platform
  signatures" (`#complete_with_platform`). It runs #broadcast's claim, simulate,
  rewind and verify steps, and writes `metadata.platform_completion` (who
  clicked, both signers, the signature) and a hub activity
  (`Studio::PostActivity`); a hub that refuses is written on the row, never a
  failure. Pause, lock and conclusion are also two-signature actions on mainnet
  but have no platform path in the app: a lock is kept on his Phantom on
  purpose (`ContestsController#update`).
- **The invariant.** `CosignPlan#platform_cosign?` holds only while
  `extra_cosigners_needed` is positive, so the platform never fills an extra
  slot and never signs where two signatures would complete the action (a settle
  retuned to two; devnet's settle threshold is 2, so a QA
  settle keeps the server plus one wallet). A nonce-anchored settle never takes
  it.

The local validator proof (`bin/v026-local-validator-proof`, test 4) shows a
settle signed by the server and the platform cosigner is refused 6046 alone,
leaves exactly one slot, and lands with one more signature.

**Setting the key (Steffon; an agent never prints it).** The same argv-free
Platform API call as [`qa-signing-key-rotation.md`](qa-signing-key-rotation.md)
step 8: the secret goes from `op` into the request body over a pipe, the Heroku
token into a `0600` header file, and only the HTTP status prints (`200` is
success). The variable accepts the base58 form or a 64-byte JSON array.

```bash
# APP=turf-monster-mainnet ITEM=solana.turf.governance.v2      (derives 3LTL…)
# APP=turf-monster-qa      ITEM=solana.turf.governance.devnet  (derives BVQH…)
source ~/.zprofile.admin
umask 077; h="$(mktemp)"
heroku auth:token | sed 's/^/Authorization: Bearer /' > "$h"
OP_SERVICE_ACCOUNT_TOKEN="$OP_ADMIN_SERVICE_ACCOUNT_TOKEN" \
  op read "op://studio-agents-admin/$ITEM/private key" \
  | ruby -rjson -e 'print JSON.generate("SOLANA_PLATFORM_COSIGNER_KEY" => $stdin.read.strip)' \
  | curl -sS -o /dev/null -w '%{http_code}\n' -X PATCH \
      "https://api.heroku.com/apps/$APP/config-vars" \
      -H "Accept: application/vnd.heroku+json; version=3" \
      -H "Content-Type: application/json" \
      -H @"$h" --data-binary @-
rm -P "$h"
```

Read it back by the boot line, the public key the booted app derived, which is
the proof the running release holds the key (it covers the JSON-array form too):

```bash
heroku logs --app "$APP" --source app -n 2000 | grep platform-cosigner
# [platform-cosigner] mainnet-beta: The platform cosigner 3LTL… signs beside the server key.
```

To check the config itself, read it as a public key only, through `heroku
config --json` and never `heroku config:get`, which the rotation SOP bans
(absent, empty and a failed read all print one bare newline). The first line is
the control (`0` is a failed read, and a `false` after it is an unset key); the
second derives the public key and refuses an empty read rather than deriving
from nothing (base58 form; for a JSON array the boot line is the read-back):

```bash
heroku config --json --app "$APP" | jq 'length, ((.SOLANA_PLATFORM_COSIGNER_KEY // "") != "")'
heroku config --json --app "$APP" | jq -r '.SOLANA_PLATFORM_COSIGNER_KEY // empty' \
  | ruby -r ./lib/solana/signer_isolation \
      -e 'v = $stdin.read; abort "EMPTY: refusing to derive from nothing" if v.strip.empty?
          puts Solana::SignerIsolation.derive_pubkey(v)'
```

Heroku's config reads can lag a PATCH by about a minute: a read-back that
still shows the old state just after a `200` is a stale read, not a failed
write. Wait a minute and read again before you re-PATCH; the boot line of the
release the PATCH made is the authoritative answer.

The field label is `private key` (spaced) on `solana.turf.governance.v2`;
confirm the devnet item's label with `op item get <item> --format json | jq
'.fields[].label'` before the read. Rollback: `heroku config:unset
SOLANA_PLATFORM_COSIGNER_KEY --app "$APP"` returns the app to two operator
signatures per settle.

#### The mint cap is the one threshold that moves during the day

`mint_entry_token` is 1 signature inside the window's cap and 3 above it, so an
unattended path does not fail on deploy — it fails partway through a busy day,
permanently until the window rolls. `Solana::Vault#mint_entry_token` therefore
reads the count the program itself keeps (`MintWindow.minted`, at
`[b"mint_window", window_index]`) and raises
`Solana::Vault::MintWindowCapReachedError` — a `ThresholdUnreachableError`
subclass — before broadcasting. `#mint_window_usage` exposes the same numbers
(`minted`, `cap`, `remaining`, `resets_at`) to callers that want to ask first.

Two consequences worth knowing before the ceremony:

- **Fiat checkout refuses BEFORE the charge.** `TokenPurchaseJob` mints *after*
  the card is charged, so a cap hit there is a customer who paid and got
  nothing, with retries that cannot heal inside the window.
  `TokensController#mint_budget_refusal` gates all four rails (Stripe, PayPal,
  Coinflow, Aeropay) at order creation and refuses a pack the window cannot
  cover. It narrows the race rather than closing it — a checkout opened with
  room can still complete after the cap fills — so the job-side refusal stays as
  the backstop and files an `ErrorLog` against the purchase. **Nothing is
  auto-refunded:** re-running the job after the window rolls resumes at
  `already_minted` and completes the order.
- **The level-up sweep yields the last slots.** It is the only fully unattended
  grinder on the mint (a 15-minute cron), so it stops at
  `cap - Solana::Vault::UNATTENDED_MINT_WINDOW_RESERVE` and leaves the tail for
  paid fulfilment. A level it defers is paid on the next pass; a purchase
  refused after the charge is not.

#### THE 3-OF-3 GAP — what breaks between the upgrade and the signer rotation

At deploy, `VaultState.signers` is still **three** keys, so every action raised
to threshold 3 is **3-of-3** until `update_signers` widens the set to five.
Nothing with fewer than all three signatures works, and there is no slack for a
lost key. Specifically:

- **The QA rehearsal driver needed the devnet retune.** On devnet this gap
  closed on 2026-10-12 (card `devnet-v026-upgrade`): the rotation seated a
  devnet-only agent key (Mack, `8UwJ…` since 2026-10-24) and `settle_contest` was retuned to 2
  on devnet only, so `conclude --cosign agent` settles with the QA server key
  plus Mack, and the v0.26 lock and close take the same two. Mainnet keeps
  `settle_contest` at 3. See `docs/qa-contest-rehearsal.md`.
- **`close_contest` becomes two-signature**, so the unattended close in
  `ContestsController` and `driver.rb#close_contest` both stop.
- **Admin season creation stops** until three wallets are present.
- **`pause` still works at 2, and `unpause` needs 3** — deliberate, so a
  compromised pair can pull the brake but never release it.
- **Mint-under-cap and Stripe fulfilment are untouched — until the cap.** The
  first 250 mints of a window are still one signature, so nothing breaks on the
  day of the upgrade. The 251st needs three, which no agent-reachable set can
  produce during the gap **or after it** (over-cap is 3 permanently, by design —
  the signer rotation widens the set, it does not lower this bar). Rails refuses
  that mint locally and fiat checkout refuses the purchase before charging; see
  "The mint cap is the one threshold that moves during the day" above. Watch
  `remaining` on a heavy grant day.

#### Upgrade ordering, for the next program that adds an account

1. **Squads upgrade** (`turf-vault/scripts/squad-upgrade.js`). The script reads
   the multisig's live members, masks and threshold and refuses BEFORE it spends
   a lamport if the keys in hand cannot both approve and execute. On **devnet it
   runs unattended**; on **mainnet it stops at a handoff** for Mr. McRitchie's
   approvals.
2. **Any new account's initialization, IMMEDIATELY.** v0.26's `init_governance`
   was this step: every vault-authorized instruction requires that PDA, `pause`
   included, so between the upgrade and the call the platform has no brake.

A new wire format needs Rails and the program to change together, so plan the
carry before the upgrade. git holds how v0.26 did it (`SOLANA_VAULT_GOVERNANCE`,
retired 2026-11-01).

### Program Upgrades — Squads multisig (OPSEC-002, 2026-05-19+)

**`anchor deploy` no longer works.** The program upgrade authority is a Squads V4 multisig vault — distinct from `VaultState`'s in-program multisig — not a single keypair. **Each cluster has its own vault PDA**: devnet `BW13kgfiG2koFn3WRkte21NW9TFygsD1ge2fNJdjH6kC`, mainnet `Bk9sS7iiSRL18vuo2KVzkeGw7EekKqxMCjrdoyGGdJm`. Every upgrade goes through the Squad. Running `anchor deploy` will fail because the Solana CLI signs as a single keypair that is no longer the upgrade authority.


**Membership and threshold — stated here once, for both clusters.** Every other
mention in this doc defers to this paragraph; a second number written down
somewhere else is how this section spent four review rounds disagreeing with
itself. Re-measured **on chain** at `finalized` on **2026-09-15**, through two
independent RPC providers and a raw-byte check of the member offsets: each
multisig carries **five members and a threshold of three**, and all five hold
mask `7` (`Initiate|Vote|Execute`) — so there are five voters against a
threshold of three, with two to spare on either cluster. Re-read at `finalized`
on 2026-09-16, membership and config-transaction history on both clusters:
unchanged.

**The two clusters do not carry the same five.** Three seats are shared
(`3Qj4v9…`, `7ZDJ…`, and the governance seat `4bKNSqkr…`, which replaced `BLSBw8…` on 2026-10-09); the other two differ:

| | devnet `7nRuVw3V…` | mainnet `4H3fP3ot…` |
|---|---|---|
| shared | `3Qj4v9…`, `7ZDJ…`, `4bKNSqkr…` | `3Qj4v9…`, `7ZDJ…`, `4bKNSqkr…` |
| cluster-only | `2eGs8G3w…` (`solana.turf.system.devnet`), `8K81…` (Xan) | `7auwTLSv…` (`solana.turf.system`), `9gACbz…` |

Two facts are easy to get wrong, and both were written down wrong before.
**Xan `8K81…` was removed from BOTH Squads on 2026-09-15, then re-seated on
devnet only.** Devnet transaction #16 removed him at 09:41:25 MDT and mainnet
transaction #3 at 09:46:55 MDT. Devnet transaction #18 added him back at
14:02:10 MDT, in the same config transaction that added `2eGs8G3w…` and removed
`9gACbz…`; mainnet has no such transaction. So "removed from mainnet only" is
wrong as history, and "removed from both" is wrong as a description of today.
**Mason `CytJ…` really is absent from both.**

Devnet transaction #17, a proposal to add `7auwTLSv…`, still reads `Active` but
can never execute: #18 executed after it, and the multisig's stale transaction
index is 18. Do not approve it expecting a membership change.

⚠ **The hot system keys hold upgrade authority, against stated policy.**
`7auwTLSv…` is a full mask-`7` member here and simultaneously the key in
`turf-monster-mainnet`'s Heroku config that signs every entry and every payout;
`2eGs8G3w…` is the same on devnet. Every other doc in this ecosystem says these
keys are "deliberately excluded from Squads". The policy is right and the chain
does not implement it. Removing them is a Squads config transaction with Mr.
McRitchie's signature, tracked as its own task — not a doc edit, and not
something to quietly restate as satisfied.

What that buys the agent differs by cluster, and it is the whole reason step 1
of the ceremony reads differently on each:

| cluster | multisig | agent-reachable seats | ceremony |
|---|---|---|---|
| devnet | `7nRuVw3VZFC6z85tYVDitPnaUHZCkqLpJRSTBNtPmtZB` | **3 of 5** | **autonomous** — the agent reaches the threshold alone |
| mainnet | `4H3fP3otjMtupk1DQDjKXYY1dWjT6LNM4H4ZWZ1XcKSX` | **2 of 5** | **handoff** — one of Mr. McRitchie's keys supplies the third approval |

Key material is referenced by 1Password item name in the McRitchie Studio
credential inventory, never pasted here. Re-derive the numbers on the day —
this is a read, it signs nothing and spends nothing:

```bash
# Prints threshold, member count and each member's permission mask.
# @sqds/multisig resolves from turf-vault/node_modules.
node -e '
const m=require("@sqds/multisig"),{Connection,PublicKey}=require("@solana/web3.js");
const [rpc,pda]=process.argv.slice(1);
m.accounts.Multisig.fromAccountAddress(new Connection(rpc),new PublicKey(pda))
 .then(ms=>console.log("threshold",Number(ms.threshold),"of",ms.members.length,
   ms.members.map(x=>x.key.toBase58()+":"+Number(x.permissions.mask)).join(" ")));
' https://api.devnet.solana.com 7nRuVw3VZFC6z85tYVDitPnaUHZCkqLpJRSTBNtPmtZB
```

`turf-vault/scripts/squad-upgrade.js` asks the same question itself before it
spends anything, and refuses the run if the keys in hand cannot both approve and
execute — so the ceremony fails at the planner rather than halfway through, with
a paid-for buffer and no way to finish. **Funding is not the blocker.** Re-measured at `finalized` on 2026-09-15: the
mainnet fee payer `BLSBw8…` holds `3576585239` lamports (3.5766 SOL). An
**upgrade** needs a buffer sized `37 + 545928` bytes, which rents for
`2774152440` lamports (2.7742 SOL) — **refunded** when the upgrade completes,
so it is a float rather than a cost. That leaves **`802432799` lamports
(0.8024 SOL) spare.** Do not size this off the ProgramData account's own
balance: `BCuQEkMK…` holds 3.8009 SOL, which is rent already paid on a
545,973-byte account at the old 6,960 lamports/byte rate, not a figure anyone
has to raise. Query the minimum (`solana rent <bytes>`) rather than multiplying
by a constant — the cluster has been lowering the rate, and it read 5,080 on
2026-09-15.

> ⚠ **DO NOT PRICE THE BUFFER OFF THE ELF'S LOGICAL END. THIS IS A TRAP THAT
> HAS NOW CAUGHT TWO READERS.** Inside the 545,928-byte program region the
> ELF's logical content ends at `e_shoff + e_shnum * e_shentsize` =
> `544328 + 9 * 64` = **544,904**, and a trailing-zero scan reports **544,889**
> because the section header table's last 15 bytes are zero. Both are *logical
> ELF content*. **Neither is the deployed file.** The loader wrote all 545,928
> bytes and Agave reads the file through EOF, and the proof is the hash: only
> `sha256` over the full 545,928 bytes gives `e71a3fce…`, the `Program SHA256`
> row in `turf-vault/docs/CURRENT_DEPLOYMENT.md`. Sizing a buffer at
> `37 + 544889` yields `2768874320` lamports and **UNDER-FUNDS it by 1,039
> bytes**, which fails the ceremony after the buffer is paid for. The same
> distinction is worked through in `app/views/contract/show.html.erb` and
> pinned by `test/views/contract_measurements_test.rb`.

So the figure to watch is **capacity**: ProgramData carries 545,928 bytes of
executable room and the deployed v0.25 file is exactly 545,928 bytes — **zero
headroom**. A v0.26 even one byte larger needs `solana program extend` first,
and that rent is NOT refunded.
**In Rails, read the vault PDA from `Solana::Config.squads_vault_pda` — never as a literal.** It resolves `SOLANA_SQUADS_VAULT_PDA` first (via `.presence`, so an EMPTY value falls through rather than resolving to blank), then falls back to a NETWORK-keyed default (mainnet-beta -> `Bk9s…GdJm`, anything else -> `BW13…H6kC`), so a mainnet build cannot present a devnet authority by omission.

**Neither deployed app sets that variable — the key is ABSENT, not empty.** So the NETWORK-keyed default is the production path on both clusters, and the env var is a runbook escape hatch for pointing an app at a fresh Squad. `SOLANA_NETWORK` is therefore what actually selects the authority: `mainnet-beta` on `turf-monster-mainnet`, `devnet` on `turf-monster-qa` (both present and non-empty).

**Check it by KEY PRESENCE — never with `heroku config:get`.** `config:get` prints a bare newline for an absent key *and* for a present-but-empty one, so it cannot tell the two states apart. This doc used to cite it as the verification method, and that is how "absent" got written down as "length 0" in a review. Ask whether the key exists instead:

```bash
# absent -> false; present -> true (even when its value is the empty string)
heroku config --json --app turf-monster-mainnet | jq 'has("SOLANA_SQUADS_VAULT_PDA")'
heroku config --json --app turf-monster-qa      | jq 'has("SOLANA_SQUADS_VAULT_PDA")'

# independent second read: the table view lists every key BY NAME regardless of
# value, so zero matching lines means the key does not exist.
heroku config --app turf-monster-mainnet | grep -c SOLANA_SQUADS_VAULT_PDA
```

Re-verified 2026-09-05: absent on both apps, with `SOLANA_NETWORK` present and non-empty on both (`mainnet-beta` len 12, `devnet` len 6).

Three readers have carried this literal and been corrected. The view (`app/views/contract/_section_admin_state.html.erb`) showed the devnet Squad on `turf-monster-mainnet` — admin-shows-devnet-authority. Then `Admin::VaultInitController` and `solana:init_vault`, whose devnet fallback was not network-keyed; because the variable is absent, that fallback is what ran, so all three readers had the SAME live symptom — the devnet Squad on the mainnet app. The controller carried a second, LATENT defect in the same expression: `ENV.fetch` does not fall back for an empty value, so a single `heroku config:set SOLANA_SQUADS_VAULT_PDA=` would have turned the wrong address into a blank one. Both readers now route through `Solana::Config.squads_vault_pda` — vault-pda-readers-diverge. The guard in `test/integration/contract_upgrade_authority_test.rb` now bans both cluster literals from **every** `app/` and `lib/` source, not just views; `app/services/solana/config.rb` is the single exempted home for them.

Use `turf-vault/scripts/squad-upgrade.js` — it builds a buffer, sets the buffer authority to the Squad vault, then proposes + approves the upgrade tx through the Squad. Treat `turf-vault/docs/CURRENT_DEPLOYMENT.md` as the canonical program identity record; use the McRitchie Studio credential inventory for current 1Password item names instead of copying key refs into this app doc.

**Post-deploy IDL re-pin (mandatory)**: After every Squad upgrade, turf-monster MUST re-pin `EXPECTED_IDL_HASH` from the **freshly built** IDL — NOT `anchor idl fetch`. Squad upgrades run only the BPF `upgrade` instruction; they do NOT update the on-chain IDL account. `anchor idl fetch` therefore returns the stale pre-upgrade IDL.

```bash
# After deploying turf-vault, re-pin the IDL file of the CLUSTER YOU UPGRADED.
# Two artifacts; they differ only in `address`:
#   mainnet -> config/turf_vault.mainnet.v026.idl.json  (--features mainnet)
#   devnet  -> config/turf_vault.v026.idl.json          (default build)
# lib/solana/idl_selection.rb owns that choice: Solana::Config applies it to ENV
# at boot, bin/deploy applies it to the TARGET app's config vars.
cp /Users/alex/projects/turf-vault/target/idl/turf_vault.json \
   /Users/alex/projects/turf-monster/config/turf_vault.mainnet.v026.idl.json
cd /Users/alex/projects/turf-monster
jq -r .address config/turf_vault.mainnet.v026.idl.json   # must be that cluster's program ID
shasum -a 256 config/turf_vault.mainnet.v026.idl.json    # → the new EXPECTED_IDL_HASH

# Commit, then deploy. bin/deploy asks that same rule which file the TARGET boots
# against, widens EXPECTED_IDL_HASH to {old,new}, pushes, then tightens to the
# hash this slug ships for that cluster. No manual heroku config:set.
git add config/turf_vault.mainnet.v026.idl.json
git commit -m "Re-pin IDL after turf-vault vX.Y.Z deploy"
bin/deploy
```

`Solana::Config.verify_idl!` will refuse to boot — and to precompile assets — in production when the file's SHA256 ≠ `EXPECTED_IDL_HASH`. Running prod against a drifted IDL silently corrupts every Borsh decode.

**Also refresh the `/contract` page — after every mainnet upgrade.** `app/views/contract/show.html.erb` (the public `/contract` transparency page) hand-maintains figures a new binary changes. Its version pill, cluster pill, and instruction and error counts read the committed IDL and `NETWORK`, so they track the re-pin; the figures below do not. `test/views/contract_measurements_test.rb` pins the page's `measured` record by version **and** sha256. That record still describes the v0.25 program (2026-09-10): the page owes a re-measure from step 1, and the test then points at `config/turf_vault.mainnet.v026.idl.json`.

1. **Binary, ELF sections, rent — from the deployed program, not a local build.** Anchor builds are not byte-reproducible, so measure the bytes that are executing. Public RPC, no credential:

   ```bash
   RPC=https://api.mainnet-beta.solana.com
   solana program show DaFv83yokwTz8msP9CzJ13eazSGk15NuUTxjkfzJzxMM --url $RPC   # ProgramData address, data length
   solana program dump DaFv83yokwTz8msP9CzJ13eazSGk15NuUTxjkfzJzxMM mainnet.so --url $RPC
   shasum -a 256 mainnet.so           # program_sha256; must equal turf-vault docs/CURRENT_DEPLOYMENT.md
   LLVM=~/.cache/solana/v1.52/platform-tools/llvm/bin   # any platform-tools version with llvm-objdump
   $LLVM/llvm-objdump --section-headers mainnet.so      # section bytes
   $LLVM/llvm-readelf --file-header mainnet.so          # ELF length = e_shoff + e_shnum * 64
   # Space and lamports of the ProgramData and Program accounts, with the slot read at:
   curl -s $RPC -X POST -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,
     "method":"getMultipleAccounts","params":[["<program id>","<ProgramData address>"],
     {"encoding":"base64","commitment":"finalized","dataSlice":{"offset":0,"length":0}}]}'
   # TODAY's rent-exempt minimums — QUERY them, one call per size. Never multiply
   # by a per-byte constant: the cluster has been lowering the rate (6,960 when
   # this program was funded, 6,333 on 2026-09-11, 5,080 on 2026-09-13).
   solana rent 545973 --url $RPC   # ProgramData: 45-byte header + the deployed file
   solana rent 545965 --url $RPC   # a deploy buffer: 37-byte header + the deployed file
   solana rent 36     --url $RPC   # the Program account
   ```

   **The deployed file is the whole program region** — `solana program dump` writes it, the loader wrote it, and Agave reads it through EOF — so it is what `deployed_file_bytes` holds and what sizes both the ProgramData account (`+ 45`) and a deploy buffer (`+ 37`). The ELF's logical content usually ends earlier, with zeros after it; that endpoint goes in `elf_content_bytes` and is printed only where the page labels it as ELF content. **Keep balances and minimums apart**: `programdata_balance` / `program_acct_balance` are what the live accounts HOLD (`getMultipleAccounts`), while `pd_rent_min` / `buffer_rent_min` / `program_acct_min` are what they would COST at that slot (`solana rent`). Then update `measured` (version, slot, date, `idl_sha256` of the re-pinned mainnet IDL, `program_sha256`).
2. **Per-instruction bytes and `.text` buckets — from a debug-info rebuild** of the deployed tag with `--features mainnet` (`CARGO_PROFILE_RELEASE_DEBUG=2 … cargo-build-sbf` → `llvm-objdump --syms | rustfilt`, dedup by address, bucket by instruction module): the deployed binary is stripped, so it cannot attribute them. Update `attributed_on` when you do. Until then the page labels them with the build they came from (`v0.19` as of 2026-09-10).
3. **Auth roles and Rails call sites** — re-audit the admin playbook's web2/web3 caller map. The playbook names any committed-IDL instruction it does not cover yet.

### The authorities console — `/admin/authorities`

**The signer console (intent first).** The operator says what should change
(Replace, Add, Remove), picks keys from the committed public roster
(`config/signer_roster.yml`, `Solana::SignerRoster`; a seated key it does not
know renders "Unknown key", and a pasted unknown key must be entered twice), reads
a before/after diff with every address in full, and presses one CTA that states
the Phantom prompt count. The server derives everything else
(`Solana::SignerPlan`): the new left-packed set; the signers (the server leads
whenever its key is seated and stays, server-held cosigners sign next, Mr.
McRitchie's seated `holder: alex` keys fill the rest, chosen and prompted in
the roster's `priority` order, 7ZDJ, 3Qj4, 9gAC, and the last signature is
always his); and the prompt count. Only keys
that stay sign, which satisfies continuity on both shapes. Operator-led rotations
(the server's own key removed) are refused on mainnet.

| Endpoint | What it does | Writes |
|---|---|---|
| `GET /admin/authorities/console` | rules (shape, slots, required, allowed intents and why not), the seated set, roster labels, candidates, any live rotation | expires abandoned rows only |
| `POST /admin/authorities/plan` | the plan, or a refusal with a stable `code` (`bad_address`, `zero_key`, `already_seated`, `not_seated`, `unknown_key_unconfirmed`, `not_enough_signers`, `no_human_signer`, `operator_led_mainnet`, `intent_not_allowed`, `shape_mismatch`, `chain_rule` + the turf-vault code) | nothing |
| `POST /admin/authorities/rotations` | re-plans the REVIEWED draft on a fresh read and refuses (`reviewed_set_mismatch`, no row) unless the set and signers equal the `reviewed_proposed` / `reviewed_authorizers` the operator read; then creates the `PendingTransaction` and builds the bytes in the same request, refusing bytes that carry any other set | the row |
| `…/:slug/rebuild`, `/broadcast`, `/cancel`, `/reconcile` | unchanged guards; `cancel` answers JSON for a declined prompt; `broadcast` stores the chain read-back on the row (`metadata.read_back`) | the row |

**The signed set is the reviewed set.** The console freezes the draft with the
plan it reviewed and sends exactly that; from the click until the rotation lands
or fails, intent, picks and paste are locked. Before Phantom is asked, the browser
checks the built bytes' set and queue against the review and cancels the row on
any difference. Added keys must be on the ed25519 curve (`off_curve`: a
program-derived address can never sign).

A `pending` rotation with no signature older than two minutes is expired before
the page reads, so no armed row ever greets the operator; a `submitted` (stranded)
row is never expired and still outranks everything.

**Server-held cosigners.** `SOLANA_COSIGNER_KEYS` (comma-separated base58
secrets, `Solana::Keypair.cosigners`, handled exactly like `SOLANA_ADMIN_KEY`:
set through the Platform API pipe, never an argument, never echoed or logged) are
keys the SERVER signs with at build time when they authorize a rotation the
server leads. They are never the fee payer, never queued for Phantom
(`signer_queue_for`), and their public halves only appear in a response. Two uses:
**window** (set by Steffon for one ceremony sitting and unset after; e.g. Mason
for the mainnet ADD, `4bKN` for the EVICT) and **standing** (Q2 option (b), Mr.
McRitchie's call). A plan counted on a held key the process no longer holds
refuses to build.

**The ceremony checklist** is `/admin/authorities/ceremony`
(`Solana::SignerCeremony`, data in `config/signer_ceremony.yml`, this cluster's
steps only). A console step shows its go/no-go read live (chain set equals the
step's start, shape agrees with the switch, server identity, window cosigners
held, no open transaction row, fee payer funded; contests in the next six hours
as a soft note) and links the console with the intent pre-filled only when every
hard check passes. A runbook step (Steffon's lane) shows only its verdict. A key
the ceremony needs that does not exist yet is written `UNMINTED:<what>`. The page
names it "(unminted)", and the `keys_minted` check blocks every step that needs it
until its public half replaces the placeholder. Mainnet's last one,
`UNMINTED:fresh-governance` (a fresh governance key, because `4bKN` was exposed),
was replaced by `3LTL…` (`solana.turf.governance.v2`), which the 2026-10-14
rotation seated in slot 0; no mainnet step holds a placeholder now.

**Open Squads upgrade proposals.** The page lists this cluster's open PROGRAM
UPGRADE proposals (`Solana::SquadsProposals`, the last ten indices) with their
approvals against the threshold and whether the connected Phantom account is a
voting seat. Vault transfers are not listed (they keep the squad-vault-ops link
flow); config changes stay in the Squads app. Each upgrade's buffer is read and
its program bytes hashed (trailing zeros trimmed, as
`solana-verify get-executable-hash` does) and looked up in
`config/turf_vault_builds.yml` for this cluster; it shows as verified only when
the program is turf-vault and the upgrade authority, the spill (where the
buffer's rent goes) and the buffer's own authority are all this Squad's vault.
**Approve** is one Phantom prompt (`signAndSendTransaction`; the member pays the
fee and no server key is on it), offered only when every check passes, and it
stays disabled while the vote is read back, so a double click raises one prompt.
**Execute stays in the Squads app**, and a config change is never approved here.
**Adding a release:** before the proposal is created, add one row per cluster to
`config/turf_vault_builds.yml` with the `solana-verify get-executable-hash` of
the verifiable build.

**It is a cosign ceremony surface.** The console collects signatures through
`cosign_signatures.collect` from its own Stimulus controller
(`signer_console_controller.js`) and declares the accounts it moves through with
`window.tmWalletSwitches`, so the wallet-changed card does not rise over a
half-collected rotation. It renders `shared/_wallet_signal`, like
`/admin/pending_transactions` and `/admin/vault_state`. See **Wallet Signal
(app-wide)** in `docs/UI_PATTERNS.md`.

**One page that reads all three authorities off the chain, and the only place a
compromised `VaultState` signer can be evicted.** Built for a specific threat
model: the WALLET is compromised, not the infrastructure — the Rails app, the
deploy pipeline and Mr. McRitchie's own machine are trustworthy and only the keys
are not. Under that model an in-app page is the right shape, because the server
is the part you can still believe. (The other scenario — the system itself
captured — is a separate standalone offline console.)

**PAUSE IS NOT A REMEDY, and the page says so.** Verified across all 23
instruction sources on turf-vault `accepted`: exactly two read `vault.paused` as a
gate — `enter_contest` (`:147`) and `enter_contest_with_token` (`:115`).
`mint_entry_token`, `grant_seeds`, `create_contest` and the username instructions
do not mention the flag at all. So a paused vault still MINTS ENTRY TOKENS and
GRANTS SEEDS: the value-creating paths a key thief would use. Pausing stops paying
customers from entering and does not inconvenience the thief. Re-derive it with
`grep -rn 'paused' programs/turf_vault/src/instructions/`.

**Why it reads rather than quotes.** When it was built, three places in this repo
stated the Squads upgrade multisig's membership and threshold and all three
disagreed — `Solana::Config` said "FOUR at threshold 3", the admin hub tile said
"2-of-3", and this file's own figure predated the two config ceremonies. The
measured answer, the per-cluster split, and the hot-key warning are stated ONCE,
under **Program Upgrades — Squads multisig** above; they are not repeated here,
because a second copy of a number is how this section came to disagree with
itself in the first place. What matters for this page is the consequence: a page
an operator opens mid-incident cannot inherit a figure somebody wrote down.
`Solana::Squads` decodes the account; `Solana::Squads.vault_pda` DERIVES
`[b"multisig", <multisig>, b"vault", 0]` under the Squads program, so the match
against the program's upgrade authority is proven rather than asserted.

| Panel | Source | Written by |
|---|---|---|
| Vault signer set | `VaultState.signers` ++ `signers_ext`, all five slots | `update_signers` — **this page** |
| Per-action thresholds | the `GovernanceConfig` PDA, or "not on chain" | `set_action_threshold` |
| Program upgrade authority | the Squads V4 multisig account | Squads' own web UI — **link out**; this page only approves a listed proposal |
| Server signing identity | `Solana::Keypair.admin` | nothing on chain |

**Squads MEMBERSHIP is deliberately out of scope** — because Squads already
ships a web UI for it, and a second, less-tested path to the same account would
be a liability. That reason holds unconditionally. The one Squads act here is an
approval of a proposal the page has read (above).

**Whether a stolen key can EXECUTE there is computed, never assumed.** The page
intersects the Squads *voting* seats with the live vault signer set and compares
that count against the Squads threshold, in four states — unread, none, below,
and at-or-above. The at-or-above branch says plainly that a holder could execute
a program upgrade and that evicting them from the vault does not touch it. An
earlier draft of both the page and this paragraph ended "so anyone short of that
can never carry one out", which was true of the numbers in front of it and is
**not a general fact**: the intended five-member vault set and the mainnet Squad
membership now name the same wallets, so the overlap can reach the threshold.
Only a voting seat counts, because a mask-1 member can approve nothing.

The link is `Solana::Config.squads_app_url`, which is cluster-keyed:
**`devnet.squads.so` is decommissioned**, so there is no cluster-flavoured host to
switch to — `app.squads.so` serves both and the cluster is carried by the ADDRESS
in the URL.

**It keys on the VAULT PDA plus `/home`, not the multisig** — and it got that
wrong until `link-squads-from-admin`. Measured in a browser 2026-09-29 on the
mainnet Squad, both directions:

```text
404  https://app.squads.so/squads/4H3fP3otjMtupk1DQDjKXYY1dWjT6LNM4H4ZWZ1XcKSX
OK   https://app.squads.so/squads/Bk9sS7iiSRL18vuo2KVzkeGw7EekKqxMCjrdoyGGdJm/home
```

So the address that resolves is `squads_vault_pda` — the same value the program
holds as `vault_state.treasury_authority` and as its upgrade authority — and
confusing it with the multisig presents as a dead link on the one page an
operator consults before proposing an upgrade. Two surfaces link out through this
builder: this page, and the admin Link Hub, which carries **two** tiles to the
same Squad home because it serves two unrelated jobs — `Squads Treasury` beside
`Treasury` in the Hub section (moving swept operator revenue out, the second hop
of collecting revenue), and `Squads Multisig` under Signing and Multisig
(changing program-upgrade membership).

#### Evicting a signer

Two steps, and the split is the design. **Arm** records the proposed set and
builds nothing, so the operator reads the exact new signer set with no clock
running. **Co-sign** mints fresh bytes at CLICK time, collects the signatures and
broadcasts. Building at arm time would hand him bytes whose blockhash dies within
~90 seconds of him starting to read — the defect that left $140 of payouts unsent
on the treasury queue for three months.

**The console nonce: no signing clock when the server leads.** A v0.26
rotation the server leads needs two Phantom signatures from two accounts in one
wallet, with a manual account switch between them. On a recent blockhash that
lost the race twice (ptx-432 and ptx-433, 2026-10-14, "Blockhash not found"
after about 70 seconds). So a server-led build anchors on the console's durable
nonce (`Solana::ConsoleNonce`): `advanceNonceAccount` is instruction 0, the
nonce's authority is the server key, and the address is
`createWithSeed(server key, "turf-signer-console", System)`, so each server key
has its own and a server-key rotation needs no env change. When it is missing
the console shows **Prepare console nonce**, which has the server create it in
one server-signed transaction (about 0.0015 SOL rent). `SOLANA_DURABLE_NONCE_PUBKEY`
is a fallback, used only while its authority is the server key. An
operator-led build (the server's key being evicted) never takes the nonce and
keeps the fresh blockhash.

Phantom does not break this, and the evidence is on mainnet. Phantom injects
Lighthouse only into a wire nobody has signed: the 2026-06-11 entries were
Phantom-FIRST, and every unsigned `create_contest` since carries 7 Lighthouse
instructions. The server-PRE-SIGNED, nonce-anchored creates of 2026-06-03,
06-05, 06-08 and 06-13 (the retired `prepare_onchain_contest` path, which
broadcast Phantom's own returned bytes) landed as
`advanceNonce | ComputeBudget | ComputeBudget | create_contest`, signed 8K81 then
7ZDJ, with no Lighthouse instruction. The console also never broadcasts
Phantom's bytes: it keeps only each wallet's 64-byte signature, and
`#broadcast` refuses any message other than the stored one.

A nonce row is not expired at two minutes: it has `NONCE_PENDING_AFTER`
(30 minutes) from its last BUILD (`built_at`; arm time would expire a slow
sitting mid-ceremony). `#broadcast` refuses a wire whose nonce has advanced, and
`#reconcile` never calls an unlanded nonce wire dead while its nonce still holds
the built value: past the lapse it advances the nonce (the server is the
authority), reads the signature again, and only then rewinds.

**Every ending kills the wire.** turf-vault's `update_signers` takes only
`new_signers` and pins nothing about the set it replaces, so a signed rotation
that never landed would re-apply its old set whenever someone sent it, for as
long as its authorizers stay seated and its nonce holds the built value.
Advancing the nonce is its only death, so `Solana::VoidConsoleNonceJob`
advances it (server-signed) whenever a nonce row ends without landing: a cancel,
the 30-minute expiry, a simulation the chain rejected, and any broadcast refusal
after the signatures (the row not pending, the set moved, the signer queue
wrong, the nonce unreadable). A build also refuses to reuse a value an ended row,
or the same row's earlier build, was signed on: it advances the nonce first,
synchronously, and builds on the new value. The request log filters `signed_tx`.

**A server-key change strands the old key's nonce**: the new key is not its
authority and cannot advance it. The rule is to ADVANCE BEFORE THE SWITCH.
Because every ending voids at once, only a live row (inside its window) or a
broadcast awaiting its verdict can hold an unspent value. Any other is an
OUTSTANDING wire: the console names it, and the ceremony's
`no_outstanding_wires` hard check blocks every console step until it is gone.
One left on an old key's nonce is reported, never "voided": advance it with the
old key, or unseat one of its authorizers (it carries exactly `required`
signatures, so with one of them unseated it cannot authorize).

**Dust blocks Prepare.** CreateAccountWithSeed refuses an address that already
holds lamports, and anyone can send some to the derived address. The console
then reads `occupied` and Prepare refuses; the remedy is a nonce created by hand
with the server key as its authority, named in `SOLANA_DURABLE_NONCE_PUBKEY`.

**An operator-led build takes a fresh blockhash.** Its account 0 is Phantom's, so
Phantom sees it unsigned and may inject Lighthouse ahead of an advance (the
2026-06-11 finding recorded on `Vault#simulate_and_broadcast`). No cosign builder
passes `durable_nonce:`; in `vault.rb` only `#build_settle_contest` and the
server-led `#build_update_signers` do.

**A WALLET THAT SIGNS CANNOT BE EVICTED BY THE TRANSACTION IT SIGNS.** Continuity
requires `threshold` of the keys that authorized a rotation to survive it, and at
three signatures against a threshold of three that means all of them. Every other
builder in `vault.rb` signs locally as `Keypair.admin`, which would make the
SERVER an authorizer of every rotation — and therefore make the server's own vault
key the one key that could never be removed. That is the key most likely to be
stolen: it sits in Heroku config on a running dyno and signs every entry and
payout. So `Vault#build_update_signers` takes a `lead_signer:` and picks its build:

- **server leads** → `build_partial_signed`, the ordinary shape; account 0 is
  filled at build time and the operator supplies the rest. `#rebuild` sends a
  `signer_queue` of `authorizers[1..]`, so Phantom is asked only for the
  cosigner (and any extras), and `#broadcast` accepts exactly that queue.
- **operator leads** → `build_lead_paid_unsigned`; NOTHING is pre-signed, account 0
  is reserved for one of his wallets which pays the network fee, and every
  signature is collected in Phantom. **This is the only shape that can evict the
  server's key.** Its `signer_queue` is the full authorizer list, lead first.

Which shape a row takes is decided on the server, from the armed plan's
`server_leads` and this process's key, never from what the browser claims;
`#rebuild` refuses a build that disagrees. `#arm` refuses any slot or authorizer
that is not a 32-byte base58 key, after stripping whitespace, and names the
value.

**The program decides the shape.** `Admin::AuthoritiesController#vault_shape!`
refuses to build when the `GovernanceConfig` PDA does not exist.

| | v0.26 |
|---|---|
| argument | `[Pubkey; 5]`, left-packed |
| signatures | `UPDATE_SIGNERS`, default 3, **floor 3** |
| empty slots | allowed as a SUFFIX only |
| reduced set | yes — this is what the page is for |

`Solana::SignerRotation` mirrors the guards **in the program's own order**,
because Anchor returns the FIRST failing constraint and stops: a validator that
checked them in a different order would name a different problem than the chain
would. Every refusal carries the program's error code.

| refusal | code | when |
|---|---|---|
| `Unauthorized` | 6000 | an authorizer is not in the on-chain set |
| `DuplicateSigner` | 6014 | a key repeats, in the set or among the authorizers |
| `SignerContinuityRequired` | 6017 | too few authorizers survive |
| `InsufficientSigners` | 6046 | fewer signatures named than the threshold |
| `SignerSetTooSmall` | 6052 | a gap; or below `required` / `max_live_threshold` / above 5 |

**The signature is stamped before verification, and the row is claimed before
the wire goes out.** Both broadcast paths — `Admin::AuthoritiesController` and
the treasury's `Admin::PendingTransactionsController` — share one rule, on the
model, because the rule decides whether money can move twice:

| step | method | why |
|---|---|---|
| derive | `Solana::Vault#signature_for_wire` | the signature is the first 64 bytes of the signed wire, so the server knows it BEFORE it sends and never needs the RPC's reply to record it |
| claim + stamp | `PendingTransaction#claim_for_broadcast!` | `pending?` is a READ; two requests both pass it and both broadcast. ONE conditional UPDATE takes the claim and writes the signature and `broadcast_at` together, so a claimed row always names its transaction. Not `with_lock` — see below |
| rewind | `PendingTransaction#rewind_broadcast!` | ONLY on `Solana::Vault::PreflightRejected` (the simulation refused, so the send was never made) or on a verdict from the CHAIN. Guarded on the exact signature proven dead |
| reconcile | `PendingTransaction#reconcile_broadcast!` | asks `getSignatureStatuses` and applies the four-way verdict (`OnchainSendVerdict#send_verdict`): `:landed` / `:failed` / `:never_landed` / `:ambiguous`. The only path that can clear a transaction which landed and FAILED, because `TxVerifier` refuses anything carrying `meta.err`. A `settle_contest` row rewinds on `:failed` or `:never_landed` only when its contest account reads Open or Locked at `finalized` (`#settle_rewind_hold`); otherwise the answer is `:contest_settled` (the account reads Settled) or `:rewind_held` (absent, any other status, or a failed read) and nothing changes |

The treasury path used to stamp the signature **after** `TxVerifier.verify!`
(one RPC call per claimed signer), so a transaction that LANDED and then met an
RPC hiccup was left `pending`, unsigned and re-broadcastable — the money moved
and the record said it had not. That was
`/tasks/broadcast-records-signature-late`. The general rule, shared with
`Cdp::OfframpSendJob`: **never let a verification step decide whether a
broadcast happened — the broadcast happened when the wire went out.**

**Why `with_lock` is not the claim.** Not because it ties up a pooled
connection — the connection is checked out for the request either way. Because
it opens a **transaction** and takes a **row lock**, then holds both across the
RPC round trips inside the block: the simulation, the send, and a confirmation
poll allowed to run 30 seconds before it gives up. A second request for the same
row would BLOCK for the whole of the first one's work and only then learn it had
lost. One conditional UPDATE gets the identical exclusion and fails the loser
immediately.

**Why the signature is stamped BEFORE the send, not the instant it returns.**
Any stamp taken from the RPC's reply leaves a claimed row with no signature
whenever that reply is lost — and every door then shuts: `#rebuild` and
`#broadcast` refuse a non-`pending` row, `#confirm` needs a signature that does
not exist, and `Admin::AuthoritiesController#cancel` refuses to discard what may
be on chain. That is the **likely** case, not a rare one: `simulate_and_broadcast`
simulates with `sig_verify: false` and `replace_recent_blockhash: true`, so the
node's own pre-flight on the send is the first check of the real blockhash and
the real signatures, and it refuses without forwarding. Deriving the signature
from the bytes removes the state entirely.

**Why no exception from the send is treated as a proof.** `Solana::Client#call`
retries `Net::ReadTimeout` and `Errno::ECONNRESET` — the faults that mean the
request was written and the answer was lost — and re-POSTs the same wire,
surfacing only the LAST exception. So a coded `RpcError` (`Blockhash not found`,
say) can be the answer to a second attempt whose first attempt already forwarded
the transaction, and a blockhash can die inside the 30-second read timeout that
produced the first fault. The caller cannot see that history. The chain is the
only witness, which is what `#reconcile_broadcast!` asks.

**Both broadcast controllers build their `Solana::Vault` above the claim.** Its
constructor validates the RPC URL and decodes keypairs, so it can raise
`InsecureRpcUrlError` or a base58 error — neither of which is
`PreflightRejected`, and so neither would give a claim back. Hoisting it takes
the whole class of constructor failures out of the claimed window.

On the authorities surface the consequence is worse than a double payout: a
second attempt after the first landed is authorized by keys the first one just
evicted, fails `Unauthorized`, and reads to the operator like his eviction did
not work. A row left `submitted` is the safe failure.

`#confirm` is the one path that still proves before it records, on both
surfaces, and deliberately: there the signature is an unverified CLIENT claim,
not one this server produced.


### Multisig Settlement Flow
1. `Contest#grade!` scores and pays entries through `Contest::PayoutSplit` (never more paid entries than the contest's payout table has places, at most `Contest::MAX_PAID_RANKS`), then calls `settle_onchain!`, then marks the contest `settled`
2. `settle_onchain!` pays each paid entry at `Entry#wallet_address`, the wallet that entered it (the one whose seeds derive its ContestEntry PDA, recorded by `Entry#record_entering_wallet` and backfilled by `bin/rails entries:backfill_wallet_address`), never `User#solana_address`; a paid entry with no recorded wallet raises `Contest::MissingPayoutWalletError` and grading refuses. It calls `Solana::PlatformCosign.build_settle` (→ `Vault#build_settle_contest`) → creates a `PendingTransaction` with the partially signed TX: on mainnet with the platform cosigner configured it already carries two of the three signatures (see "The platform's second signature"). The builder measures the serialized wire and raises `Vault::SettleTooLargeError` past 1,232 bytes; any raise rolls the whole grade back, so a contest never reads `settled` without a queued settlement
3. Admin visits `/admin/pending_transactions` (Treasury page)
4. Clicks "Co-sign" → the server rebuilds on a fresh blockhash. With `SOLANA_PLATFORM_COSIGNER_KEY` set (mainnet: `3LTL…`), the server signs twice (admin `4S39…` and the platform cosigner) and Phantom signs once, from his chosen wallet: the third and final signature. Without it, Phantom signs the cosigner slot and the extra slot. The server simulates, broadcasts and verifies. A nonce-anchored row (a cluster with its settle nonce on) is cosigned with `bin/settle-nonce` instead (below)
5. On-chain: per-winner SPL transfer `prize_pool` PDA → winner USDC ATA (PDA-signed by `VaultState` seeds); contest status → Settled

### Durable-nonce settlement

A settle can be built on a durable nonce so the cosigner signs whenever he gets
to it and the signed bytes stay valid until the nonce advances. The decision and
what is owed are in `docs/CHAIN_IS_THE_RECORD.md` section 5. It has no Phantom
leg: Phantom puts Lighthouse ahead of `advanceNonceAccount`, which must be
instruction 0, so the Treasury page refuses Co-sign and Rebuild on a nonce row.

**Selection.** `config/settle_nonce.yml` names, per cluster, `enabled`, the
`nonce_account`, and the `cosigner` (a vault signer and the nonce authority).
`SETTLE_DURABLE_NONCE=1|0` overrides `enabled` for the cluster the app runs on.
Both clusters are off, so every settle builds on a recent blockhash for Phantom.
An enabled cluster with a blank or malformed key raises at grade, and the grade
rolls back. On `v0.26` a nonce settle holds at most three paid entries in one
transaction; a fourth is refused at build.

**Operator steps (devnet).** The cosigner keypair is the 1Password item
`solana.turf.settle-cosigner.devnet` (studio-agents): write its `credential` to a
0600 file and pass the path. The offline commands load no Rails and call no RPC.

```bash
bin/settle-nonce show ptx-<id> --out settle.b64        # server: the row, its slots, its wire
bin/settle-nonce describe --in settle.b64              # offline: check nonce, slots, message sha256
bin/settle-nonce sign --in settle.b64 --keypair cosigner.json --out signed.b64
bin/settle-nonce sign --in signed.b64 --keypair third.json --out signed.b64   # v0.26 third signer
bin/settle-nonce submit ptx-<id> --in signed.b64       # server: checks, claims, broadcasts
```

- On `v0.26`, reserve the third slot first: `bin/settle-nonce rebuild ptx-<id>
  --extra <vault signer>`. Rebuild also re-anchors a row whose nonce has advanced.
- Submit refuses a wire whose message is not the row's, a slot that is not
  validly signed, and a nonce that has advanced; nothing is sent. A preflight
  refusal returns the claim. A sent settle is recorded by
  `Contests::SettlementSweepJob`, or sooner by Reconcile on the Treasury page.
- If a sent settle never lands and the row returns to pending, submit the same
  signed file again while the nonce has not advanced.
- One settle per nonce account is in flight at a time: when one lands, any other
  row built on the same value needs a rebuild and new signatures.

**Mainnet: off, and what Alex provides first.**
1. A Ledger, and its pubkey seated as a mainnet `VaultState` signer through his
   signer rotation.
2. A mainnet nonce account whose authority is that Ledger, created by Alex
   (`solana create-nonce-account <nonce keypair> 0.0015 --nonce-authority
   <ledger pubkey> --keypair usb://ledger --url <mainnet RPC>`).
3. A Ledger signer for the settle message. The Solana CLI has no command that
   signs an arbitrary transaction message, so `bin/settle-nonce sign --keypair
   usb://ledger` refuses by name. `bin/settle-nonce message` prints the message
   bytes (base58) for a signer that can, and `bin/settle-nonce attach --pubkey
   <ledger pubkey> --signature <base58>` verifies and adds the signature.
4. The `mainnet-beta` entry in `config/settle_nonce.yml` filled and turned on by
   a reviewed PR.

> ⚠️ `grade!` marks the DB `settled` (writes `payout_cents` + TransactionLog credits) once the settle PT is queued, even if it is never cosigned — the sweeper deliberately skips treasury PTs, so no alert fires on an un-cosigned settle. Cosign promptly or winners stay unpaid on-chain.

## Navbar Balance

`display_balance` helper shows the user's on-chain **USDC + USDT combined** (operator request 2026-06-10 — the pill is total spendable dollars; the `/account` tiles stay per-currency) for **all** wallet types — there is no DB-balance tracking in v0.16. Cache-first + non-blocking: it sums the cached `usdc_cache_key` + `usdt_cache_key` values (60s TTL), returns `nil` when both are cold ("loading" — the pill is hidden until the client hydrate paints it), and never issues an RPC on the render path. The `/admin/usdc_balance` JSON endpoint's `balance` field is the same combined sum (per-currency `usdc`/`usdt`/`seeds` ride alongside); it is the one `AdminController` action excluded from `require_admin` (self-only; audit #27). The blocking reads live in `ApplicationController#fetch_navbar_hydrate` → `Vault#fetch_wallet_balances` + `sync_balance`, fanned out in parallel threads, which also warms the caches.

**Balance refresh system**: **`refreshSession()`** (→ `/account/session_refresh`) is THE single page-load hydrate — the layout's `hydrateNavbar()` calls it on every load, and the gear sidebar calls it on demand. It updates the combined balance slot (`[data-balance-display]` for the amount, `[data-free-entry-label]` for the "✨ Free Entry" stand-in at $0-with-tokens, picked by `applyBalanceSlotRule`), the ✨ badge (`updateNavTokens`), the seeds bar, `$store.session.usdcCents`/`usdtCents`/`tokensAvailable`, and the wallet tiles. The token count follows the wallet that can sign in the active session: managed address for web2, Phantom address for web3. Entry success does not call `refreshSession()`; both board success branches lower the store immediately through `mirrorTokenSpend()` when the server returns `token_consumed`, while server-side cache invalidation makes the next hydrate authoritative. `refreshBalance()` (→ `/admin/usdc_balance`) is the lighter balance+seeds-only sibling; `refreshBalanceDelayed(ms)` waits (default 10s) then calls it — spins the navbar refresh icon during the wait. **Wallet tiles**: both hydrate paths call `updateWalletTiles(data)` — any page subscribes a readout by tagging an element `data-wallet-tile="usdc|usdt|sol|tokens"` (the `/account` Identities row; its Refresh Wallet button is the `walletRefresh` factory in `shared/_alpine_factories.html.erb`). Null fields (flaked RPC) never overwrite a prior render.

## Wallet Types

- **Managed (web2)**: Server generates an Ed25519 keypair and stores the secret encrypted (via `MANAGED_WALLET_ENCRYPTION_KEY`), signing on behalf of the user. USDC still lives in the user's own ATA.
- **Phantom (web3)**: User connects the Phantom browser extension (or any Wallet-Standard wallet) and signs transactions directly.

Client signing paths run a network-intent guard before wallet requests. The guard compares Rails env to the app's configured Solana cluster (`production` → Mainnet, everything else → Devnet); unknown or mismatched cluster state opens the `network-guard` modal and requires an explicit checkbox acknowledgement before signing. Phantom does not expose its selected wallet network to websites, so this is an app-cluster/environment guard rather than a browser-readable Phantom-network assertion.

## Hard Escrow Contest Creation (Phantom-driven, 2026-05-18+)

Contest creation transfers the prize-pool USDC from the creator's Phantom wallet into the **per-contest `prize_pool` PDA** `[b"prize_pool", contest_id]` (authority = `VaultState`) — real hard escrow, not just a number on a PDA, and **not** a shared vault balance. Dual-signer: the admin bot pays SOL rent, the creator's Phantom signs the USDC transfer.

**Write ordering (changed 2026-09-05, PR #551 — the old text here said the opposite):** the DB row is written **BEFORE** the broadcast, not after. The row is saved `status: :pending` carrying the slug-derived PDA, the money then moves, and the row is promoted to `open` only once the transaction is verified.

The reason is which failure you would rather have. Broadcasting first meant any raise between the broadcast and the insert — an RPC read-back, an S3 banner upload, a NOT NULL column — left the creator's prize pool in the vault with **no Rails row at all**, and `Entries::OnchainReconciler` is rooted in Contest rows, so that state was not merely unreconciled but unreachable. Writing first inverts it: a crash leaves a **row with no money**, which is sweepable. So the database no longer "always reflects committed on-chain state" — a `pending` row means *written, not yet verified*, and that is the point.

1. Admin fills form + submits → `POST /contests` (`ContestsController#create`)
   - Click-time prechecks: on-chain `Contest` PDA must not exist; creator's USDC must cover the prize pool. Insufficient-USDC modal includes a "Mint $500 Test USDC" recovery button.
   - Server builds a fully unsigned `create_contest` TX with both required signature slots reserved (admin payer + creator). Returns the unsigned TX + a signed `params_token`.
2. Client: `phantom.signTransaction(tx)` only. The browser serializes the Phantom-signed wire with the admin slot still empty and posts it back; it does not simulate, broadcast, or poll.
3. `POST /contests/finalize` (`ContestsController#finalize`) — collection route, no `:id`.
   - `Vault#create_contest_expectation` rebuilds the create_contest instruction from the server's own draft (fee schedule, payouts, prize pool, lock timestamp, slug-derived PDA), and `Solana::Cosign::Expectation` judges the signed wire against it — same accounts in the same order, same data — before the admin key signs anything.
   - **Step 1 — the write-ahead row.** Saves the Contest as `status: :pending` with the derived PDA and `skip_onchain_callback = true`, before a single lamport moves. The flag (plus `onchain?` being true once the PDA is set, plus `create_onchain!`'s own `return if onchain?`) is what stops the legacy `Contest#create_onchain!` after_create callback from broadcasting a SECOND, house-funded `create_contest`. Saving here also moves the column-level failures ahead of the money.
   - **Step 2 — the broadcast.** Rails admin-cosigns, simulates, broadcasts, waits for confirmation. Past this line the money is real.
   - **Step 3 — stamp the signature immediately**, before any read-back that can raise. The row stays `pending`: a broadcast is not a verification.
   - **Step 4 — verify** via `verify_solana_transaction!` (OPSEC-010 — matches the `create_contest` discriminator + expected accounts).
   - **Step 5 — promote** the row to `open`.
   - **Step 6 — attach the banner** last, logged and never raised: an S3 upload of a user-supplied file is the widest failure window in the method and the least worth losing a contest over.

### Sweeping a stranded `pending` contest

A crash anywhere in steps 1-5 leaves a `pending` row behind. `Contests::PendingReconciler` (service + `PendingContestReconcilerJob`, every 15 minutes in `config/schedule.yml`) resolves them, **read-only on chain** — it never signs, broadcasts or transfers:

| On-chain read of the derived Contest PDA | Verdict |
|---|---|
| Account **present** | **Promote** to `open`. `create_contest` `init`s the Contest PDA, `init`s the prize-pool token account and CPIs the creator's USDC transfer in ONE atomic instruction, so the account existing **is** the funding proof. |
| Account **absent**, no signature on the row | **Delete** the row. No send was ever stamped, so no money moved, and the row is only squatting on a uniquely-indexed slug its creator cannot reuse. |
| Account **absent**, signature on the row | **Ask the chain about the signature** (`OnchainSendVerdict`). Failed, or proved never landed (finalized height past the recorded ceiling): delete. Landed with no account: flag. Anything else: leave it for the next sweep. |
| RPC **fault** | **Leave it.** An unreadable chain is not evidence of absence — folding the error into "absent" would let a rate limit delete a funded contest. |
| PDA does not match the slug, or entries/messages/a landing page reference it | **Flag** (`onchain_reconcile_flagged_at` + `ErrorLog`) and never touch it again. A human reads the chain. |

Rows younger than `RECONCILE_AFTER` (10 minutes) are never touched — an in-flight finalize is indistinguishable from a strand by inspection.

**The delete and the stamp take the same row lock** (2026-12-31). A delete rests on "no send has started", and `#finalize` stamps its signature on the row just before its bytes leave. The two could cross: the sweep read a row with no signature, a finalize stalled past the ten-minute gate stamped and sent, and the sweep then deleted on the copy it had read. So the sweep takes the row's lock and reads it again before it deletes; a signature that appeared since its chain read means a send it has not judged, and the row waits for the next sweep. `ContestsController#stamp_create_signature!` takes the same lock, and a row that is gone raises there, so nothing is sent for it (a bare `update!` on a deleted row matches nothing and raises nothing).

**Do not gate the promote on a positive prize pool.** `create_contest` validation #5 accepts `any_fee_set || prize_pool > 0`, so a fee-charging contest with a zero prize pool is legal on chain; requiring a positive pool would delete a real, funded contest.

Until the sweep runs, a retry of the same slug is refused by the DB guard rather than by the chain, and the error message says so — including that no payment was taken and that it clears itself.

### Legacy server-only fallback

`Contest#create_onchain!` (via `after_create_commit`) is preserved for Rails console / scripts / tests (`Rails.env.test?` auto-skips). An uncertain send whose contest is on chain is adopted with the status the caller asked for (`Contests::PendingReconciler#reconcile(adopt_as:)`). The old `POST /contests/:id/prepare_onchain_contest` was retired on 2026-10-07: it built a Phantom-co-signed create on the production durable nonce, and nothing called it. `confirm_onchain_contest` remains drawn; the production UI does not use it.

## Onchain Entry — three payment rails, one confirm gate

All three end at `Entry#confirm!` / `#confirm_onchain!`, which enforce the payment-proof (`tx_signature`), lock-time, exactly-`picks_required`, no-locked-games, per-user-limit, and sybil checks.

1. **Managed-wallet token-consume** — managed user with an `EntryTokenAccount`: `Vault#enter_contest_with_token` signs with the server-held keypair; consumes the token (no USDC moves), awards seeds, then `bust_entry_tokens_cache!`.
2. **Managed-wallet USDC** — `Vault#enter_contest` signs **both** the admin (payer) and user (server-managed keypair) slots and broadcasts directly. SPL transfer user-ATA → `op_rev` ATA. There is no DB-balance or PDA-balance deduction — neither exists in v0.16.
3. **Phantom-direct** — Phantom-FIRST (2026-06-06): `prepare_entry` selects an unconsumed token owned by `web3_solana_address` first and builds `enter_contest_with_token`; otherwise it builds the currency-funded `enter_contest`. Both wires are fully unsigned (admin reserved as fee-payer + nonce-authority but NOT signed) and the server records the funding choice plus token PDA on a `PendingTransaction`. Phantom signs first; the client POSTs the signed wire bytes to `confirm_onchain_entry`, which admits only the recorded instruction/funding pair, admin-cosigns (`Vault#cosign_and_broadcast_entry` via `Solana::Transaction.cosign_wire`), runs a `simulateTransaction` pre-flight, broadcasts **server-side**, then verifies (`TxVerifier`) and runs `Entry#confirm_onchain!`. If Phantom dismisses or invalidates the unsigned request, `discard_prepared_entry` safely expires only that user's signatureless PT and a user-tapped **Try Again** refreshes session state before `prepare_entry` builds fresh wire bytes; no page reload is required. Signed PTs are never discarded because they may have been broadcast. `recover_pending_entry` resolves those signed entries stranded by a mid-flight refresh (also TxVerifier-gated — Lazarus audit #1) and invalidates spent-token caches on both full verification and the already-active shortcut.

**Currency selection (2026-06-10)**: `prepare_entry` takes a strict `currency=usdc|usdt` param (default `usdc`). USDT is rejected unless the contest's `accepts_usdt` flag is set — only contests whose on-chain `entry_fee_by_currency` slot 1 was funded at creation accept it, and that array is **immutable** after `create_contest`, so contests created before 2026-06-11 stay USDC-only forever (the program rejects `currency_idx: 1` with `EntryFeeNotSet` 6027). The endpoint ensures the user's ATA for the SELECTED mint and threads `currency_idx` (0=USDC, 1=USDT) into `build_enter_contest` + the `PendingTransaction` metadata. Client: `#board-config` carries `acceptsUsdt`, the flow auto-picks USDC-first/USDT-fallback, and `eligibilityBlocker(session, neededCents, { acceptsUsdt })` only counts USDT funds on accepts-USDT contests.

(There is one unified `enter_contest` instruction — the old `enter_contest_direct` was removed in v0.16. Phantom users' navbar balance decreases live after the transfer; no DB balance is tracked for any wallet type.)

## Seeds System (On-Chain)

Seeds are awarded on-chain per the active **Season**'s `seed_schedule` (turf-vault v0.11.0+). Default schedule is `[25, 19, 14, 10, 7]` — entry index 0 → 25 seeds, index 4+ clamps to slot 4. No DB column for the seeds count — read from the `UserAccount` PDA via `Solana::Vault#sync_balance`. UI-derived levels: `level = seeds / 100 + 1` (`SEEDS_PER_LEVEL = 100`); class methods `User.level_for(seeds)`, `seeds_toward_next_level(seeds)`, `seeds_progress_percent(seeds)`. The active season is tracked in `SeasonConfig.current_season_id` (Rails singleton); the on-chain `Season` PDA lives at `[b"season", season_id_le]`. Compute an entry's award via `Solana::Vault.new.seeds_for_entry(entry_num)`. Progress-bar partial `_seeds_bar.html.erb` (navbar via `_user_nav` + contest show via `_slate_progress_xp`); level-up confetti; "Free Entry Earned 🎟️" badge in the entry-confirm modal. The level-up token is **minted automatically**: a trusted fresh seed snapshot calls `LevelUpTokenMintJob.nudge`, which updates the denormalized mirror and immediately enqueues a targeted run. The target re-reads live chain truth through `Tokens::LevelUpGrant` before minting, and the client polls the canonical session hydrate with bounded backoff so the token badge appears without a reload. The every-15-minute `LevelUpTokenMintJob` cron in `config/schedule.yml` remains a recovery sweep for missed enqueues and RPC outages. Both paths mint one `EntryTokenAccount` per milestone under the **deterministic** `source_ref` `levelup:<deployment>:<wallet-hash>:<level>` (the deployment is `qa` or the Rails env; the wallet hash is the first 16 hex of `sha256(address)`, kept short because `padded_source_ref` raises past 64 bytes). Because the PDA is `sha256(source_ref)` and the program `init`s it, a repeat mint collides on-chain — so retries and overlapping runs cannot double-grant, and the chain itself is the ledger of which levels are paid. **The wallet and the deployment are both in the ref because neither is in the PDA seeds**: `entry_token_pda` derives from `sha256(source_ref)` under the program id alone, and `SOLANA_PROGRAM_ID` defaults to the SAME devnet program for development, test and QA — so a ref keyed only on `users.id` made QA user 7 and a local dev user 7 collide on one account, where the loser's mint fails forever. The PDAs outlive the database, so a QA reset reproduces it wholesale. The sweep's candidate query is pure SQL against the denormalized mirror, so an idle run issues **zero** Solana RPCs: the partial index `index_users_on_pending_level_up_grants` carries the predicate `level > entry_tokens_granted_level` and is keyed `(entry_tokens_swept_at, id)` — the sweep's own `ORDER BY` — so the batch is read straight off it in rotation order. `entry_tokens_swept_at` is stamped on **every** pass (minted, nothing owed, unevaluable, or raised) purely to send a just-visited row to the back of the queue; it is never a record of payment, which remains `entry_tokens_granted_level` and advances only on proof. Rotation is what stops a permanently stuck row from occupying the batch and starving every user behind it. A user the sweep cannot evaluate — no `UserAccount` PDA at their address, so on-chain seeds cannot be read — is reported with a named log line **and** an `ErrorLog`, never skipped silently. The mint count is clamped to the same `owed` figure `/admin/free_entries` computes (`seeds / 100 - tokens.length`), so it never pays over an operator's manual mint — that page remains the manual backstop, its arithmetic unchanged. `User#level` is persisted by `update_level_from_seeds!` from trusted server-side chain reads.

The per-season schedule above is authoritative for Turf Monster; update this doc and the active `SeasonConfig`/vault setup together when changing rewards.

## Rake Tasks (`lib/tasks/solana.rake`)

- `solana:init_vault` — initialize the vault on devnet. Args `INIT=true SIGNERS=addr1,addr2,addr3 THRESHOLD=2` (optional `TREASURY=<squads_vault_pda>`, otherwise `Solana::Config.squads_vault_pda` — `SOLANA_SQUADS_VAULT_PDA`, then the NETWORK-keyed cluster default; it is never a fixed literal, because `treasury_authority` is PINNED at initialize time and a devnet Squad pinned on mainnet cannot be swept to). OPSEC-013-gated in production. There is no `force_close` arg — the `force_close_vault` instruction was removed in v0.16; teardown = redeploy the program.
- `solana:health` — pre-flight before any cluster flip: genesis-hash match + program-exists-on-RPC + IDL-hash match. Exits non-zero on mismatch. **A check that could not RUN is reported as such, never as a tick** — the program-exists step reads `Solana::Vault.ensure_program_id_live!`'s tri-state return (`:live` / `:cached` / `:unverified`) rather than inferring a pass from the absence of a raise. That guard fails OPEN on purpose (`TokenPurchaseJob` depends on it), so against a rejecting endpoint the task used to print `✓ PROGRAM_ID exists on RPC` one line below `getGenesisHash failed`. It also passes `force: true`, so a ≤5-minute cache entry cannot answer for the CURRENT endpoint, and it builds its `Solana::Client` inside a rescue so a fat-fingered endpoint is diagnosed instead of raising past every check.
- `solana:idl_hash` — print the committed IDL's SHA256 (the value for `EXPECTED_IDL_HASH`).
- `solana:verify_idl` — run `verify_idl!` against the committed IDL.
- `solana:airdrop` — airdrop SOL to admin.
- `solana:check_balance` / `solana:check_admin_balance` — read on-chain SOL/USDC balances.
- `solana:mint_usdc` — mint test USDC to the admin ATA (`AMOUNT=<dollars>`, default 100). **Devnet only — hard-aborts on live production (OPSEC-020).** QA apps are exempt: they boot as Rails production but set `QA_ENV=true`, so `AppFlags.live_production?` reads false there and the devnet tooling stays usable.
- `solana:fund_wallets` — fund a set of wallets (dev bring-up).
- `solana:generate_keypair` / `solana:test_encryption` — managed-wallet key tooling.
- `solana:reencrypt_managed_wallets` — re-seals every managed-wallet row under the current `MANAGED_WALLET_ENCRYPTION_KEY`, verifying each under that key ALONE before writing it. `DRY_RUN=1` writes nothing. Exit 0 only when every row verifies, 1 when any row does not, 2 when the configuration is refused. See [Rotating the managed-wallet key](#rotating-the-managed-wallet-key-managed_wallet_encryption_key).
- `solana:verify_managed_wallet_keys` — read-only count of the rows that open under the current key alone. Exit 0 only when all of them do.
- `solana:reconcile` — run `Solana::Reconciler` over all users (on-chain account-presence / state checks; no pooled balance reconciliation).
- `solana:reconcile_contest CONTEST=<slug>` — compare an on-chain contest's entry count + slot-0 `entry_fees` against the DB.

## Public faucet endpoint

`/faucet` is a public route — GET renders a marketing page; POST mints test USDC to the requester's wallet via `Vault#mint_spl(amount_lamports, mint: Solana::Config::USDC_MINT, to: wallet)`. Used by the "Mint $500 Test USDC" recovery button in the insufficient-USDC modal during Phantom-driven contest creation. `FaucetController#claim` mints via `Vault#mint_spl` directly (not the `solana:mint_usdc` rake task) and guards itself: it raises "Faucet is production-disabled" when `Rails.env.production?` and requires `Config.devnet?`.

## RPC endpoints — server vs browser

There is **one** RPC endpoint, and it is the server's. No page is handed one.

| | Constant / method | Env var | Who holds it |
|---|---|---|---|
| Server | `Solana::Config::RPC_URL` | `SOLANA_RPC_URL` | Rails, Sidekiq, rake. May carry an api-key. |
| Browser | none | none | Nobody. `Solana::Config.public_rpc_url` and `SOLANA_PUBLIC_RPC_URL` were deleted on 2026-12-31 (see "The browser makes no RPC call" below). A value left in an app's environment is read by nothing. |

**The bug this split closes.** Six surfaces used to emit `RPC_URL` verbatim into
the response body — `body[data-solana-rpc-url]` in `layouts/application` and
`layouts/modal_preview`, `#cosign-config[data-rpc-url]` on the three admin
cosign pages, and `@page_config[:rpc_url]` on `/proof-of-reserves`, which is
UNAUTHENTICATED and additionally renders the value as visible page text. Five of
the six are still guarded by
`test/integration/rpc_credential_not_in_browser_test.rb`; the sixth stopped
existing when `layouts/modal_preview` was deleted on 2026-09-09. On
`turf-monster-mainnet` that constant is a Helius endpoint carrying an `api-key`
query param, so every page load shipped the credential to every browser. The
`solana:health` / `solana:preflight` rakes had redacted the same constant before
printing it to a terminal since launch; the DOM was the one place that did not.

**`/proof-of-reserves` left this list on 2026-12-30.** It no longer reads from
the browser, so it hands the browser no endpoint at all. The server reads the
accounts (`Solana::ReserveReader`, below) and the page renders the figures.

Redacting the CONSTANT is not the whole job. `Solana::Client::InsecureRpcUrlError`
and `URI::InvalidURIError` both embed the entire credentialed endpoint in their own
`.message` (the gem interpolates `@rpc_url.inspect`), so an exception printed or
logged raw republishes the key beside a correctly-redacted constant. Use
`Solana::Config.redact_message(e.message)` for any exception on this path —
`redact_rpc_url` returns `***` for a whole sentence, destroying the diagnostic.
`Solana::ClientLogger` applies the same redaction to `outbound_requests.endpoint`
and `.error_message`: failed RPCs always log, and a key rotation drives a burst of
failures, so that table was re-recording the OLD key at the moment of rotation.
(Rows written before that fix still carry it — purging them is an ops task.)

**There was a browser endpoint, and it is gone.** From
redact-helius-key-from-browser until 2026-12-31 a resolver
(`Solana::Config.public_rpc_url`) chose an endpoint safe to render: an explicit
`SOLANA_PUBLIC_RPC_URL`, else `SOLANA_RPC_URL` when it carried no credential,
else the cluster's public endpoint. On mainnet that last step was the live one,
and the public endpoint refuses every browser, so each flow built on it was
broken (next section). `PUBLIC_CLUSTER_RPC_URLS` stays: the server uses it
(`Solana::QaSignerRotation`).

### The browser makes no RPC call (2026-12-31)

**The defect.** The layout put `data-solana-rpc-url` on every `<body>`, and two
player flows built a web3.js `Connection` on it. With `SOLANA_PUBLIC_RPC_URL`
unset, mainnet pages carried `https://api.mainnet-beta.solana.com`, and that
endpoint answers 403 to any request with an `Origin` header, which is every
browser request. So:

- **Phantom cash-out**: the player signed, the house cosigned, the row was
  claimed `sending`, and the page's `sendRawTransaction` was refused. Nothing
  was broadcast.
- **Username rename**, desktop and Phantom mobile: signed, then refused at the
  page's broadcast.
- **Username rename**, Solflare and Backpack mobile: the wallet broadcast, the
  page polled `getSignatureStatuses` at the same endpoint for 60 seconds and
  gave up. The name was on chain and never written in the app.

There is no browser-safe mainnet endpoint to fall back to, and the keyed
provider URL must never be rendered. So the attribute is gone from the layout,
`pollConfirmation` is gone from `solana_utils.js`, and the server sends and
confirms.

**`Solana::SignedRelay`** (`app/services/solana/signed_relay.rb`) is the shared
piece. It holds no key and signs nothing. `verify!` takes the bytes a wallet
returned and the bytes the server built, and refuses unless all of these hold:

| Check | Refusal |
|---|---|
| Legacy wire that parses (a versioned message is refused) | `unparseable` |
| Fee payer is the one the server built with | `fee_payer_mismatch` |
| Signer set is exactly the built one: the fee payer plus the one expected wallet | `signer_set_mismatch` |
| Every instruction equals a built one, byte for byte. ComputeBudget is capped and Lighthouse assertion variants are the only additions (the rules of `Solana::Cosign::Expectation`, shared with the entry and cash-out cosigns) | `unexpected_instruction` and the Expectation's own reasons |
| Exactly one instruction of the app's program, with the expected program id, the exact expected data (discriminator and arguments) and the expected leading accounts | `instruction_mismatch` |
| Blockhash is the built one | `blockhash_mismatch` |
| Every signature slot is filled and each signature verifies against the message | `signature_invalid` |
| The transaction signature (slot 0) is the one recorded at build | `signature_mismatch` |

`simulate!` runs the provider's simulation before anything is claimed, so a
program refusal is provably unsent. `broadcast` never raises: it answers
`:sent`, `:already_processed`, `:expired` (blockhash not found) or
`:uncertain` (timeout, provider fault), and logs with the provider URL
redacted. `read_status` is one history-searched `getSignatureStatuses`.

**Rename.** `Usernames::Rename` (`app/services/usernames/rename.rb`) owns the
flow, on a `PendingTransaction` row with `tx_type: "set_username"` (kept out of
the treasury queue by `PendingTransaction.operator_queue`).

1. `POST /account/update_username` builds the wire (`Vault#build_set_username`:
   the admin is fee payer and signs at build, so the transaction signature is
   known before the wallet sees it), records the row, and answers the engine's
   `needs_step` with a token that names the row.
2. `POST /account/relay_username` takes `{token, signed_tx, encoding}` (the app
   broadcasts: desktop, Phantom mobile) or `{token, signature}` (the wallet
   broadcast: Solflare, Backpack). The first is verified as above, simulated,
   claimed, then sent. The second sends nothing and is accepted only when the
   signature is the recorded one. Both are idempotent.
3. `POST /account/username_status` answers `pending`, `confirmed`, `failed` or
   `expired`. A status read that fails is `pending`, never `expired`.
4. `POST /account/confirm_username` finalizes from the server's record and
   ignores the `proof` the page sends. `Solana::TxVerifier` now also pins the
   instruction's full data, so a `set_username` for one name cannot stand as
   proof of a rename to another (a gap in the earlier verify: it checked the
   discriminator, the signer and the writable account, not the arguments).
5. `Usernames::RenameReconcileJob` (every 2 minutes, `config/schedule.yml`)
   finalizes every open row whose transaction landed, closes the ones that
   failed or expired, and gives up with an `ErrorLog` after 24 hours. A rename
   that landed is written whether or not the user came back. The job does not
   grant the first-username seed bonus: that stays in the user's own request.

**Phantom cash-out.** `Cdp::OfframpSendsController#cosign` judges, cosigns and
simulates as before, claims the row, then broadcasts the cosigned bytes itself
and answers `{state: "pending", tx_signature}`. The cosigned bytes no longer
return to the browser. `POST /cdp/offramp/send_status` reads the chain for the
page (`confirmed` records the send and schedules `Cdp::OfframpPollJob`), and
`Cdp::OfframpRelayVerifyJob` does the same without a page. A `failed` or
`expired` send is left for `#cosign`'s existing counted re-arm when the user
retries; neither new path rewinds a row or sends a second wire.

**Throttles.** Rack::Attack `wallet_relay/user` (10 a minute) and
`wallet_relay_status/user` (60 a minute), and `Solana::RelayThrottle` per
wallet address inside each action (6 a minute to relay, 60 a minute to read).

**Still broadcasting from the browser: nothing.** `/admin/vault_state` (pause
and unpause) and `/admin/vault_init` were the last two; see "The operator's
vault actions" below.

**Guards.** `test/integration/no_browser_rpc_guard_test.rb` (source scan with
NO exception, nothing in `app/`, `lib/` or `config/` reads the deleted
resolver, rendered pages with a keyed server URL, the rename endpoints'
answers), and four Playwright files that answer 403 to any browser JSON-RPC
request and assert none was made: `e2e/rpc_url_public.spec.js`,
`e2e/username_rename_callback_registration.spec.js`,
`e2e/offramp_house_pays_fee.spec.js`,
`e2e/admin_vault_server_broadcast.spec.js`.

### The operator's vault actions: pause, unpause, initialize (2026-12-31)

**Who signs a pause on mainnet.** Not the Squad. `pause` is an instruction of
the turf-vault program gated by the VaultState signer set: the fee payer and
one more seated signer, both signing the transaction (`unpause` needs three
since v0.26). In the app the fee payer is the server key (`SOLANA_ADMIN_KEY`,
`4S39…` on mainnet, `solana.turf.server`), which signs at build as it always
has, and the second signature is the operator's own Phantom wallet, one of
`MULTISIG_SIGNERS`. The Squad holds the program's upgrade authority and the
treasury; it is not a VaultState signer and has no pause.

**The page is the mainnet procedure.** `/admin/vault_state` is the only pause
path in this repository. There is no rake task, no job and no platform cosign
for it ("Pause, lock and conclusion ... have no platform path in the app",
above).

**The defect.** The page sent the signed transaction from the operator's
browser, on the endpoint the deleted resolver chose. On mainnet that was
`https://api.mainnet-beta.solana.com`, which answers 403 to any request with an
`Origin`. So the operator signed in Phantom, `sendRawTransaction` failed, and
the vault stayed open. The same was true of unpause and of vault init.

**Now.** Phantom signs exactly as before. The server sends.

| Step | Where | What |
|---|---|---|
| Build | `POST /admin/vault_state/pause`, `/unpause`, `/admin/vault_init/build` | Unchanged, plus `relay_ticket`: the built wire and the facts it was built from (cosigner, reason, extras, signers, threshold, treasury authority), the admin's id and the time, sealed with `ActiveSupport::MessageVerifier`. No database row and no cache: the brake does not depend on either. |
| Sign | the operator's Phantom | Unchanged. The server never holds this key. |
| Send | `POST /admin/vault_state/relay`, `/admin/vault_init/relay` | `Solana::OperatorRelay#relay!` validates, simulates, sends through `Solana::Config.client`. |
| Read | `POST .../relay_status` | `Solana::OperatorRelay#status`. The page reads it every 2 seconds until a final state. |
| Record | `POST .../confirm` | Unchanged: `Solana::TxVerifier` reads the transaction and the audit log is written. |

**What the server checks before it sends** (`Solana::OperatorRelay`, on top of
`Solana::SignedRelay#verify!`), each a refusal with nothing sent:

- the ticket is this server's, unaltered, built by this admin, for an action
  this page serves, and under 5 minutes old (30 minutes to read a status);
- the signed wire is the built one: same fee payer, same blockhash, the same
  instructions in the same order (program, ordered accounts, data). A wallet
  may add Lighthouse assertions only, and ComputeBudget is read and capped
  (`Solana::Cosign::Expectation`);
- outside ComputeBudget and Lighthouse there is exactly one instruction, of
  this app's program, with the data the server derives again from the
  ticket's facts (not from the wire);
- the leading accounts are the fee payer, the named wallet and the VaultState
  PDA, and the signers are exactly the fee payer and the named wallets;
- every signature slot is filled and each verifies against the message;
- the chain does not already know the signature (a replay answers with the
  chain's own state and sends nothing).

Then it simulates. A program refusal in simulation is `not_sent` with the
program's error named. A simulation that could not run does NOT stop the send:
the node's own preflight still runs, and a brake that will not send because a
read failed is worse than one that does.

**The brake's time budget** (2026-12-31, `Solana::WallClock`). The client's
wait budget and `Solana::Deadline` bound the sleeps between a call's attempts,
not the time an attempt spends on the wire (10 seconds to connect, 30 to read,
up to three attempts). Against a provider that accepts a request and never
answers, each of the relay's three calls ran about 95 seconds, so a pause
could take nearly five minutes to say anything. The relay is now bounded on
the wall clock:

| Budget | Seconds | Covers | When it is spent |
|---|---|---|---|
| `PRE_SEND_BUDGET` | 4, shared | the status read (and its verdict), then the simulation | The step is **skipped**, not waited on. The message names what was skipped. The node's preflight still judges the wire. |
| `SEND_BUDGET` | 8 | the send | `send_unclear`: "The node did not answer the send within 8 seconds". Never `not_sent`: a send that was cut off may have left. |
| `STATUS_BUDGET` | 4 | one status poll | `status_unread`. The page asks again in 2 seconds. |
| `BUILD_BUDGET` | 8 | a pause or unpause build (state read, blockhash) | 422: "nothing was built and nothing was sent. Try again now." |
| `CEILING_BUDGET` | 2 | the block-height read after a build | The ticket is sealed with no ceiling, so it never reads `expired`. |

`#relay!` answers within 12 seconds (4 + 8), under half the router's 30.
Measured with every step hung: 12.04 seconds
(`BRAKE_WORST_CASE=1 bin/rails test test/services/solana/operator_relay_test.rb -n /worst/`).
Four seconds is about ten times a healthy status read and simulation together
and still fits the client's first retry; eight fits its first two around a
slow send.

**One wire.** The bytes sent are the bytes the wallet returned. The relay
holds no key and builds nothing, so every retry of the send (the client posts
again after a rate limit) carries the same transaction, with the same
signature; the chain takes it once. A second, different transaction exists
only when the operator builds and signs again on the page.

A call that is cut off writes its `outbound_requests` row as a failure
(`Solana::ClientLogger::CutOff`), not as a 200.

Not bounded: the page load itself (`GET /admin/vault_state` reads the
VaultState once, under the client's own timeouts). A page that is already
open pauses within the budgets above.

**The cache store may be down.** Every action of the two pages runs inside
`CacheFailsafe.during` (`lib/cache_failsafe.rb`): a store operation that
raises is a miss, a `fetch` runs its block, a write or delete answers false
(the guard is prepended over `ActiveSupport::Cache::Store`, and in front of
the live `Rails.cache` object, so a store class that defines `read` itself is
covered too).
That covers the navbar's reads, the engine's theme tag in the layout and the
`Rails.cache.delete` in each confirm step, which used to turn a verified
transaction into a 422. Production's Redis store swallows its own errors, so
this was latent. Not covered: the Rack::Attack throttles, which run before
any controller and rely on the store's own error handler.

**No key, no new signing path.** `Solana::OperatorRelay` and
`Solana::SignedRelay` hold no key and call no signer
(`test/services/solana/operator_relay_test.rb` holds that with a source scan
and with a relay run while every key loader raises).

**States, as the operator sees them** (`admin/shared/_operator_relay_panel`):

| State | Meaning | The page |
|---|---|---|
| `not_sent` | Refused, or the program refused it in simulation. Nothing left the server. | Final. Button back. |
| `sent_unconfirmed` | The node took it; the chain has no final verdict. An error seen only at `processed` is this state too, with the message "FAILED (NOT FINAL)" and the error named: that block can still be dropped. | Keeps reading. After 30 seconds says so and gives the button back. |
| `send_unclear` | The node gave no clean answer, did not answer the send within 8 seconds, or this app did not answer the page. | Keeps reading the chain by the signature. |
| `confirmed` | On chain, no error. | Verifies on the server, reloads. |
| `failed` | Landed at `confirmed` or `finalized`, and the program returned an error (named, with its code). | Final. Button back. |
| `expired` | Not found, more than five minutes after the build, and the chain's finalized block height is past the last valid height sealed into the ticket at the build. It can no longer land. A ticket built while the height could not be read never reaches this state. | Final. Button back. |
| `status_unread` | The RPC provider did not answer the read. Says nothing about the transaction. | Keeps reading. |

After 6 minutes with no final state the page stops reading and says so. No
state is a spinner.

**Throttles.** Rack::Attack `operator_relay/user` (10 a minute) and
`operator_relay_status/user` (60 a minute), and `Solana::RelayThrottle` per
admin inside each action at the same limits. Authorization is each
controller's own `require_admin`.

**CSP.** The two pages enforce `connect-src 'self'` plus LogRocket's hosts, in
every environment (`Admin::OperatorRelayActions`). The app-wide policy still
says `connect-src 'self' https: wss:`: narrowing it for every page needs the
list of hosts the payment and wallet SDKs call, measured in production
reports, and is not done.

**Tests.** `test/services/solana/operator_relay_test.rb`,
`test/controllers/admin/operator_relay_endpoints_test.rb`,
`e2e/admin_vault_server_broadcast.spec.js` (the three actions in a browser, on
a staged chain: `TestController#stage_operator_chain`),
`test/services/solana/wall_clock_test.rb`, `test/lib/cache_failsafe_test.rb`.

**The drill.** `docs/operator-wallet-drill.md` is the checklist the owner runs
with his own wallets on QA, then the two mainnet steps.

**The test endpoints.** Every `TestController` action is refused outside test
and development by one `before_action` (`require_test_or_development`); the
routes' `unless Rails.env.production?` admits a staging dyno
(`test/controllers/test_controller_env_guard_test.rb` asks every route).

**The Phantom cash-out retry.** `prepare_send` used to refuse every row in
`sending`, so after a failed or expired send the page's "start the cash-out
again" answered 422 and `#cosign`'s re-arm could not be reached. It now builds
again for a `sending` row only when the verdict on the recorded signature is
`:failed` or `:never_landed`; it rewinds nothing. `#cosign` still reads the
chain again and is the only place a row is rewound, so a second transfer is
never signed while the first could still land.

**One verdict for every broadcast row** (`OnchainSendVerdict`, since
2026-12-31, send-verdict-needs-confirmed). The cash-out, the treasury queue
(`PendingTransaction#reconcile_broadcast!`), the rename, the contest-create
sweep and this panel all judge a sent transaction by the same rule:

| What the chain shows | Verdict |
|---|---|
| No error, at `confirmed` or `finalized` | `:landed` |
| An error, at `confirmed` or `finalized` | `:failed` |
| Any status at `processed`, with or without an error | `:ambiguous`: that block can still be dropped |
| No status, inside five minutes of the broadcast | `:ambiguous` |
| No status, past five minutes, finalized block height at or below the recorded last valid height | `:ambiguous` |
| No status, past five minutes, finalized block height **past** the recorded last valid height, and the status read again after the height is still absent | `:never_landed` |
| No status, and the block height cannot be read, or no height is recorded | `:ambiguous` |

The recorded height is a ceiling: the block height read after the wire was
built, plus 150 (a blockhash's life), plus a 150-block margin
(`OnchainSendVerdict.blockhash_ceiling`). It is stored in
`cdp_ramp_transactions.last_valid_block_height`,
`pending_transactions.last_valid_block_height`,
`contests.onchain_last_valid_block_height` and the operator relay's sealed
ticket. A row with none is given one by its first verdict read, which is
sound because the wire already exists; it only starts the count later. The
five-minute rule is kept as a floor and is never the proof. A wire anchored
on a durable nonce is not bounded by a block height: it is dead only when its
nonce account, read at `finalized` and owned by the System Program, no longer
holds the value the wire was built on (`PendingTransaction#send_expiry_proof`).
An account under any other owner, or a reply that names no owner, proves
nothing. `:ambiguous` rewinds nothing, rebuilds nothing and signs nothing.

**The verdict carries the status it was judged on**
(`OnchainSendVerdict#judge_send`, a `Judgment` of verdict and status). When
the caller's first read is absent, the verdict comes from the second read,
which can show a landing or a failure. A caller that logs, shows or stores
what the chain said reads `judgment.status` or `judgment.err`, never its own
first read. `#chain_send_verdict` is the same call for a caller that needs the
verdict alone.

**A write that acts on a verdict names the signature it judged.** The chain is
read up to three times between loading a row and acting, and another run can
move the row in that time. `CdpRampTransaction#reset_failed_send!`,
`#rearm_after_failed_send!`, `#mark_sent!` and `#mark_sending!` are each one
UPDATE conditional on the status and signature they expect, as
`PendingTransaction#rewind_broadcast!` is. Each answers whether it won, and a
retry is queued or built only on a win.

**Proof of reserves reads on the server.** Measured 2026-12-30:
`api.mainnet-beta.solana.com` answers 403 to any request that carries an
`Origin` header, which is every browser request, so the page's nine browser
reads all failed and no visitor saw a balance. `/proof-of-reserves` now reads
through `Solana::ReserveReader`:

- One `getMultipleAccounts` call covers every listed contest's Contest PDA and
  prize-pool token account, through `Solana::Config.client` (`SOLANA_RPC_URL`).
  Read-only: no key, no signature, no transaction.
- The answer is cached 45 seconds (`FRESH_FOR`) in `Rails.cache`, so the
  provider sees about one call per window whatever the traffic. A failed read
  is held 15 seconds (`FAILURE_HOLD`). The `proof_of_reserves/ip` throttle caps one IP on a cold
  window. A Redis outage turns off both (they share it); every load then reads the chain.
- It checks before it trusts: the program owns the Contest account, the
  discriminator is `Contest`, the account's own `contest_id` equals
  `sha256(slug)` (which ties the database's Contest address to the
  slug-derived pool), and the pool is a 165-byte SPL token account of
  `USDC_MINT`. Anything else is `:unreadable`.
- A read with no good row is `:unavailable`. When every listed Contest account
  reads null the banner says "Balance unavailable", never "Solvent" over $0.00.
- One reader on a cold cache: the first request takes a short lock and reads,
  the others wait for its answer, so eight loads at once make one provider
  call. A waiter that gets no answer reads for itself.
- A read that fails is never a zero. The page shows "Balance unavailable" with
  the time of the last good read, shows no total unless every contest was
  read, and keeps the Solana Explorer links in every state. A prize-pool
  account the cluster says does not exist is a real answer and reads $0.00,
  labelled as absent.
- Failures log `[proof-of-reserves] read failed` with the provider URL
  redacted, and one `ErrorLog` per 10 minutes.

Guards: `test/integration/rpc_credential_not_in_browser_test.rb` (every browser
surface, plus a standing ban on any `.erb` or `app/javascript` file naming the
server constant at all) and `test/integration/no_browser_rpc_guard_test.rb` (no
page is handed any RPC URL, with no exception).

## RPC wait bounds

Three bounds apply to the waits between retries of a server-side RPC call.
None of them bounds the time one attempt spends on the wire: that is the gem's
open and read timeout.

| Bound | Value | Where |
|---|---|---|
| Per call | 5 s in a request, 2 s for a navbar hydrate read, 15 s in a job | `SolanaWaitBudget`, `Solana::Client::DEFAULT_WAIT_BUDGET` |
| Per request | 25 s from the start of the request | `Solana::Deadline::WEB` |
| Per job | 120 s from the start of the job, or `SOLANA_JOB_DEADLINE` | `Solana::Deadline.job_seconds`, `ApplicationJob` |

Each call waits the smaller of its own budget and the time left. A call the
deadline stops raises `Solana::Deadline::Exceeded`. A web request answers it
503 with `Retry-After` and `error_code: "RPC_DEADLINE"`; `/api/v1` answers 503
`rpc_deadline` in its own envelope. An action that rescues every error answers
it as it answers any other RPC failure.

Two things run outside the deadline, under their per-call budget:

- A `sendTransaction` and every call after it in the same request or job. So
  `Exceeded` means that request or job sent nothing.
- The calls in `Solana::Deadline::LONG_BUDGET`: the ones that spend a player's
  money or decide whether a spend landed. A new call of that kind is wrapped in
  `Solana::Deadline.long_budget(:name)` and gets a line in that list.

## Boot alignment guard (OPSEC-039) and rotating the server RPC key

`SOLANA_RPC_URL` carries a provider key on mainnet, so it will need rotating.
That used to be unsafe. The alignment guard
(`config/initializers/solana_network_alignment.rb`) rescued exactly one class,
`Solana::Client::RpcError` — but an unauthorized provider answers with a body
that is not JSON at all, and solana-studio's `Solana::Client#call` runs
`JSON.parse(response.body)` with no rescue of its own. The resulting raw
`JSON::ParserError` walked past the rescue and **aborted boot**, including at
slug compile — so revoking the old key took the app down AND blocked the deploy
that would have fixed it. Enumerating the exception classes a hostile upstream
can produce was the mistake; there is no complete list.

The guard now separates two outcomes, and only one of them is fatal:

| Outcome | What it proves | Behaviour |
|---|---|---|
| Genesis hash came back and **disagrees** | the RPC really is a different cluster | **refuses to boot** (unchanged) |
| Unreachable, unauthorized, non-JSON, or no hash | nothing about alignment | logs at ERROR with the endpoint **redacted**, continues boot |

Refusing to boot on the absence of evidence turns a third-party outage into a
self-inflicted one, and this hook runs during slug compile, so it would take the
remediation path down with it. The degraded log line says the guard did not run;
the transaction paths surface the underlying error at the point of use.

**Rotation order.** Set the new `SOLANA_RPC_URL`, deploy, confirm
`bin/rails solana:health` is green, then revoke the old key. Revoking first is
now survivable — the app boots and logs `alignment check INCONCLUSIVE` — but
on-chain reads degrade until the new key is live.

`solana:health` carries the same widening, so on a rejected key it reports
`getGenesisHash failed: JSON::ParserError` and still reaches its verdict instead
of aborting at step 2 with a stack trace.

Guards: `test/initializers/solana_network_alignment_test.rb` (drives the real
initializer against real non-JSON bodies over a real socket, and asserts BOTH
halves — the indeterminate cases boot, a real mismatch still refuses) and
`test/tasks/solana_health_unauthorized_rpc_test.rb`.

## Per-environment system wallets (`SOLANA_ADMIN_KEY`)

Every deployed app's `SOLANA_ADMIN_KEY` must be **its own environment's system
wallet, and no other environment's**. `config/solana_signers.yml` names each
environment's PUBLIC key; `lib/solana/signer_isolation.rb` derives the public
key a loaded secret signs as and compares it to that registry.

- **`bin/deploy`** checks every app the registry names (turf-monster-mainnet
  and turf-monster-qa) in its pre-flight. It ships in **warn** mode: a finding
  prints and the deploy continues. `mode: enforce` in the yml, or
  `SIGNER_ISOLATION=enforce` in the deploying shell or on an app, makes it
  refuse. Either source can escalate; neither can relax a committed enforce.
- **Boot**, on deployed apps: one `[signer-isolation]` log line, and on a
  finding one ErrorLog row from `web.1`. It never refuses.

**Resolved:** the 2026-09-25 finding (QA held production's key, `8K81…`) closed
when QA took its own key, `2eGs…`, in release v276; its boot line reads
`signer isolation (qa): OK`. The ceremony and its dry-run tool:
[`qa-signing-key-rotation.md`](qa-signing-key-rotation.md) and
`bin/qa-signer-rotation`.

## Rotating the managed-wallet key (`MANAGED_WALLET_ENCRYPTION_KEY`)

Every managed wallet's Ed25519 secret sits in `users.encrypted_web2_solana_private_key`,
sealed under a key derived from `MANAGED_WALLET_ENCRYPTION_KEY`. The procedure lives
in the hub: `mcritchie-studio/docs/agents/agents/steffon/sops/credential-rotation.md`
(Phase 2). This section is the code it drives.

**Deploy before rotate.** Everything below exists only on a release that carries
`managed-wallet-key-rotation`. Merged is not deployed. On an older release the
first config write strands every managed wallet, and the old task reports
success. The SOP's Gate 0 proves the running release has the code before
anything is minted.

**Why it was unsafe before `managed-wallet-key-rotation`.** `Solana::Keypair` read
one key and nothing else, and `solana:reencrypt_managed_wallets` decided a row was
done by its `v2:` prefix. The prefix names the scheme, not the key. After a key
swap every row still read `v2:`, so the task skipped them all, printed
`0 migrated, N already v2, 0 failed`, and exited 0 — while every managed wallet
had become undecryptable.

**The two-key window.**

| Env var | Seals | Opens |
|---|---|---|
| `MANAGED_WALLET_ENCRYPTION_KEY` | every new ciphertext | yes, tried first |
| `MANAGED_WALLET_ENCRYPTION_KEY_PREVIOUS` | never | yes, only while set |

A `v2:` payload is opened by trial: current key, then previous. That is safe
because the scheme is authenticated (AES-256-GCM under `load_defaults 8.1`): a
wrong key raises `InvalidMessage` rather than returning bytes. No key identifier
is stamped into the ciphertext. The defect was a label trusted as proof of a
key, so the only proof accepted now is opening the row with the key.

**The migration**, per row (`Solana::ManagedWalletRotation`):

1. If the current key ALONE opens it and the secret derives the stored
   `web2_solana_address`, it is already new. Nothing is written.
2. Otherwise it is opened with the previous key (or the legacy scheme, for an
   untagged row), and it must derive the stored address.
3. `DRY_RUN=1` stops here and counts it as would-migrate.
4. The exact plaintext is re-sealed under the current key and read back under
   the current key alone, then compared byte for byte in memory. Nothing is
   logged.
5. The row is written by compare-and-swap, so a row that changed during the
   run is never clobbered.

Each row is its own atomic write. A run that dies halfway leaves every row
whole — old or new — and both keys still open both. Re-running finishes the job.
After the walk, an independent recount opens every row under the current key
alone. The run exits 0 only when that recount is complete.

The last line of a run is the verdict. The counts above it are the evidence:
`total / migrated / already-new / failed` and `Read-back: N of M`.

**Refusals (exit 2, nothing read or written)**, when `…_PREVIOUS` is set:

- the new key is absent;
- the new key is not 64 hex characters (what `SecureRandom.hex(32)` mints);
- the new key equals the previous one, even ignoring case or whitespace;
- `…_PREVIOUS` is set but empty (what an empty `$OLD` writes).

With no `…_PREVIOUS` set, the task is the OPSEC-015 legacy→v2 migration. Every v2
row must already open under the current key, or it FAILS. It never reads a swapped
key as "already v2" again.

**What rotation does NOT do.** It re-seals the envelope; it never changes a
wallet's private key. Every ciphertext sealed under the OLD key — in Postgres
backups, forks, followers, or a dump — stays openable by the old key forever. If
the old key is compromised, rotating protects nothing an attacker already copied.
That is an incident: move funds to fresh wallets and destroy the old backups.

Guards: `test/tasks/solana_managed_wallet_key_rotation_test.rb` (the regression
and every path above, driven through the rake task and graded by exit status),
`test/services/solana/keypair_rotation_test.rb`,
`test/services/solana/managed_wallet_rotation_test.rb`.

## Solana Auth Security

- **SIWS / nonce replay prevention**: Solana sign-in nonces include a timestamp with an enforced 5-minute expiry; the nonce is deleted from the session before verification (delete-before-verify) to prevent replay. Signature verification is host-bound (`Solana::AuthVerifier`, OPSEC-018).
- **TX verification**: `Solana::TxVerifier` binds a submitted signature to the expected instruction + signer + server-re-derived PDA before any DB state is credited (OPSEC-010).

## Error namespace

turf-vault custom errors start at **6000** (`errors.rs`). Anchor framework **3000-range** errors (e.g. 3012 `AccountDidNotDeserialize`) signal **schema drift** between the deployed program and an on-chain account — i.e. an IDL/layout mismatch — **not** a vault error. Key codes: `ContestNotOpen` 6003, `ContestAlreadySettled` 6006, `SettlementOverflow` 6008, `ContestNotCancellable` 6029, `ContestLocked` 6034, `ContestConcluded` 6035. Codes 6011/6012/6019/6028 are retired-but-kept for numbering stability. **6017 `SignerContinuityRequired` is live**: `update_signers` raises it on every deployed program since v0.20.

<!-- citation-guard: external (2 citations) — both name turf-vault Rust instruction sources, which this repository does not contain; no line number written here can be checked from turf-monster -->

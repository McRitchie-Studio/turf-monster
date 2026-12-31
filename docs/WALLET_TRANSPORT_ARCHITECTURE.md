# Wallet Transport Architecture

**Status:** Wired for **every user-facing flow that can cross the redirect** —
contest entry (both boards), create contest, bundle provisioning and username
rename — each riding ONE call site for both transports
(`/tasks/collapse-inline-entry-call-site`, `/tasks/migrate-account-wallet-flows`,
`/tasks/migrate-remaining-entry-flows`, solana-studio 0.9.2).
**Wallet export is not migrating** — it signs a message rather than a
transaction, and the message is key-bearing; see "Wallet export cannot cross the
redirect" below. Sign-in still rides the undocumented Phantom `signIn` deeplink.
The design below describes the target; the **Scope** table records what has
actually landed.
**Written:** 2026-09-07 · **Last corrected:** 2026-09-20
**Adapter recommendation (2026-09-10, awaiting Mr. McRitchie's ratification):**
keep this protocol and narrow it rather than adopt a maintained adapter; the
evidence, and what would re-open the question, are in
[WALLET_ADAPTER_EVALUATION.md](WALLET_ADAPTER_EVALUATION.md).
**Task:** https://mcritchie.studio/tasks/wallet-transport-architecture-doc
**Spans:** turf-monster · solana-studio · studio-engine

> **Code is law, for the citations here.** A `path:NN` names this repo's code,
> and a bare `:NN` inherits the nearest preceding path — file context resets at
> each `##` heading. `test/docs/workflow_citation_docs_test.rb` reddens when one
> stops landing on the symbol or literal its prose names. That symbol check
> reaches **0 of the 2 citations** here. The other **2** ride the weaker LITERAL
> fallback — both on `.js` files, where the guard reads no definitions — so a
> green one proves the quoted words are in the cited lines, not that the code is.
> It was three until 2026-09-20: the third named the `walletOps.resume` wrapper
> in an intent partial, and went out with the wrapper (§7). Code in a GEM is named by file and symbol instead, written
> `solana-studio: path#symbol`, and checked against the gem the lock resolves: a
> gem line number would rot on an unrelated `bundle update`.
> **One blind spot left.** A citation inside a markdown TABLE used to anchor on
> the WHOLE table, so a symbol named in any row could satisfy it; a row now
> anchors only on itself (`/tasks/citation-anchors-across-table-rows`), which is
> why every row here names its own symbol. What no check can tell is that a
> sentence describes the wrong thing.
> §7 went stale twice with nothing reading it, and a coordinate check would have
> missed both times; its version claim has a test of its own, described there.

---

## The problem in one paragraph

`window.walletProvider` models exactly one way of reaching a wallet: an object
injected into the page. That is true of a desktop extension and of a wallet's own
in-app browser, and it is false of every ordinary mobile browser. On iOS Safari
and Android Chrome there is no injected provider, `detect()` returns `null`, and
every call site that does `provider.connect()` throws. The result is not a
degraded mobile experience — it is a **crash with a JavaScript error string in a
user-facing modal**, and it reaches every on-chain flow the app has.

This is not a bug in any one flow. It is a hole in the abstraction, and each
feature built on that abstraction falls through it in turn.

## How it presents

Reported 2026-09-07 from iPhone Safari on `turfmonster.media`, on a contest the
user was entering **with a free entry token**:

```
Preparing Transaction
null is not an object (evaluating 'provider.connect')
```

Confirmed in the LogRocket replay: four identical failures across two page loads
(so not a race), preceded by `Navigated to /auth/phantom/callback?…` — the user
had signed in successfully **through the Phantom deeplink** minutes earlier.

That pairing is the whole diagnosis. Sign-in took the redirect road. Entry tried
to take the injection road. Only one of the two roads is modelled.

## The two transports

| | Inline | Redirect |
|---|---|---|
| Where it works | Desktop extension, Wallet Standard, wallet in-app browser | iOS Safari, Android Chrome |
| Shape | `await provider.op()` resolves in the same page | The page is **destroyed**; the result returns on a callback URL |
| State lives in | JS closures | Must be serialized to survive navigation |
| Modelled today | ✅ `wallet_provider.js` | ✅ solana-studio `walletOps` + `redirectProvider` (gem 0.8.0+, wired here by turf PR 632); it was ❌ one-off and Phantom-only when this was written |

A promise cannot survive a navigation. That single fact is what the design has to
be built around; everything below follows from it.

## Current state

*A snapshot as of 2026-09-07, kept for the reasoning. What has landed since is
in the **Scope** table below.*

### What exists and works

- `app/javascript/wallet_provider.js` — `KeypairProvider`, `PhantomProvider`,
  Wallet Standard discovery (`_wsWallets`), and the `walletProvider` registry.
  `detect()` was keypair → Phantom → first Wallet-Standard wallet → `null`. It
  now returns a redirect provider on a phone (`7c113e4a`, turf PR 632); today it
  starts at `app/javascript/wallet_provider.js:520`.
- `solana-studio/app/views/solana_studio/_phantom_deeplink.html.erb` —
  `startPhantomDeepLink(linkMode, currentUserId)`. Generates an x25519 keypair,
  fetches a nonce, journals to `phantom_dl_*` in localStorage, redirects to
  `https://phantom.app/ul/v1/signIn`.
- `studio-engine/app/views/solana_sessions/phantom_callback.html.erb` — the
  return leg, 344 lines then. Reads `phantom_dl_step`, decrypts with
  `nacl.box.open.after`, POSTs the verify. (Its line numbers are dropped: the
  file lives in a gem and has grown since.)
- `window.nacl` — loaded from a **blocking, SRI-pinned** tag in
  `app/views/layouts/application.html.erb`. Deliberately not the async
  `deeplink_assets` loader, because the callback reads nacl at parse time.

### The three defects

1. **`startPhantomDeepLink` never enters the provider registry.** It is wired
   straight into the wallet picker. `detect()` cannot return it, so no flow
   except sign-in can use it.
2. **It implements `signIn` only.** `startPhantomDeepLink` has no deeplink
   `signTransaction` or `signAndSendTransaction`. Since this was written,
   solana-studio `accepted` gained both in
   `app/assets/javascripts/solana_studio/redirect_provider.js` (PR #35) — but
   they are **unreleased** (absent from v0.7.0) and no consumer view references
   them, so nothing reaches turf-monster until a solana-studio release plus a
   floor and lock bump.
3. **It is Phantom-hardcoded**, down to the global's name. The picker's
   `canDeepLink` getter tests `typeof startPhantomDeepLink === 'function'`, and
   `showPhantomDeepLink` names Phantom in its identifier.

### A factual correction

`solana-studio/app/views/solana_studio/modals/_wallet_connect.html.erb` stated,
until solana-studio PR #35 corrected the comment hours after this was written:

> *"Solflare and Backpack keep their install rows either way — there is no deep
> link for them, so the download page is still their only path."*

**This is false**, and it is why a Solflare or Backpack user on an iPhone is sent
to a **desktop extension download page** — a silent dead end, arguably worse than
Phantom's crash, which at least produces an error. Verified against vendor docs
2026-09-07; see the adapter table below. **The comment is now fixed; the
behaviour is not** — Solflare and Backpack still get install rows, so the dead
end below is live and this section still describes work to do.

---

## Design

### 1. Transport is a first-class property of a provider

```js
provider.transport  // 'inline' | 'redirect'
```

`detect()` stops returning `null` on mobile and returns the appropriate redirect
provider. Call sites stop needing to know what platform they are on.

### 2. Providers declare capabilities, and the UI gates on them

```js
provider.can('signTransaction')   // → true | false, for THIS wallet on THIS device
```

**This is the single most valuable rule in the document.** Tonight's crash
happened because a button rendered without anyone asking whether the wallet
behind it could do the thing. The Solflare download dead end has the same root
cause. Capability-gated rendering means an unsupported combination shows an
honest message instead of a button that throws — including for wallets that do
not exist yet.

Every entry point that leads to a signature owes this check before it paints.

### 3. Wallet operations become declarative intents with static handlers

The thing that cannot survive a redirect is the closure. So the resume handler
must be registered at page load, keyed by name:

```js
walletOps.define('contest_entry', {
  prepare:  async (ctx)               => { /* POST prepare_entry → { ptx_slug, tx } */ },
  complete: async (ctx, { signature }) => { /* POST confirm_entry */ }
});

// call site — identical on every platform and every wallet:
walletOps.run('contest_entry', { contestId, currency });
```

- **inline transport** — `run` executes connect → prepare → sign → complete as
  one async function. **Connect comes FIRST, and the order is the point:**
  `prepare` is a server round trip that MINTS something (here, a prepared
  transaction row with a fresh blockhash), so running it before the wallet has
  said who it is spends a real record to discover the wrong account is
  connected. That is what `run(..., { expectedAccount })` protects.
- **`run` never sends.** Signing and broadcasting are different
  responsibilities, and for a CO-SIGNED transaction — the entry's shape, with the
  admin signer slot deliberately empty — the wallet must not broadcast at all.
  `complete` is told which happened (`sendStrategy`) and owns the RPC. An intent
  whose transaction cannot be wallet-broadcast declares `signOnly: true`; note
  that the inline path signs-only regardless, so a flow that WANTS the wallet to
  send sees that only on the redirect transport.
- **the transaction is base58 wire bytes on every transport**, because a
  `solanaWeb3.Transaction` cannot be written to the journal and so cannot survive
  a page death. The inline provider converts, in both directions, through a codec
  the gem requires by name (`deserializeTransaction` / `serializeTransaction` —
  `INLINE_TX_CODEC` in `app/javascript/wallet_provider.js`).
- **redirect transport** — `run` executes prepare, journals the intent, and
  redirects. The callback page reads the journal, looks the op up **by name**,
  and calls `complete`.

Naming the handler statically is the one discipline this imposes on call sites,
and it is the price of surviving page destruction.

### 4. A slug crosses the redirect — alongside the bytes, not instead of them

**Corrected 2026-09-09 against the shipped gem.** An earlier draft of this
section claimed "the client never carries transaction bytes across the redirect —
only a slug", and that is not what the transport does. `runRedirect` journals
`{ op, ctx, state }` verbatim, `state` is whatever `prepare()` returned, and
`requireWireTransaction` **insists** that it contain `transaction` as base58 wire
bytes — because `signingHop` reads `intent.state.transaction` on the callback
document to build the wallet payload. The unsigned transaction is in
`localStorage`, on every intent, by design. (`solana_studio/wallet_journal.js`
repeats the older claim in its own header; the code one file over is the
authority.)

What the slug actually buys is the **server-side** half. The entry flow creates a
prepared-transaction record (`ptx_slug`, via `prepare_entry`, retired by
`discard_prepared_entry`), so the bytes the wallet signs can be validated against
a row the server minted rather than trusted as they come back. Username rename
needs no slug: `update_username` mints its challenge and a signed `token` before
the hook is ever called, and `confirm_username` re-verifies the broadcast
transaction with `TxVerifier` regardless of what the journal carried.

**What this means for what may become an intent.** An unsigned transaction in
`localStorage` for ten minutes is acceptable: it is public, it is inert without a
signature, and the chain is the real boundary. A *credential* is not, and the
journal has no way to hold one safely — which is what rules wallet export out
below.

### 5. The send strategy branches per wallet

**Corrected 2026-09-07 against vendor docs — an earlier draft of this document
got this wrong.** Phantom has **deprecated** its `signAndSendTransaction`
deeplink: *"The signAndSendTransaction deeplink is deprecated. Use
signAllTransactions or signTransaction instead."* The page no longer documents
any parameters.

So there is no single mobile send path:

| Wallet | Mobile send |
|---|---|
| Phantom | `signTransaction` deeplink, then **the app broadcasts** — on the SERVER since 2026-12-31 (the page posts the signed bytes to the flow's relay endpoint and polls its status endpoint; no browser `sendRawTransaction`, no `pollConfirmation`) |
| Solflare | `signAndSendTransaction` — live and recommended, wallet broadcasts |
| Backpack | `signAndSendTransaction` — live and recommended, wallet broadcasts |

The adapter must express both without leaking the choice to call sites. The
hoped-for simplification — deleting the client-side broadcast on mobile — does
**not** apply to Phantom, which is the wallet most of our users hold.

### 6. The journal is a state machine, not a single-shot record

**Corrected 2026-09-07:** an earlier draft said only Phantom lacked the two-hop
problem. In fact **no wallet has a documented `signIn`**, so mobile sign-in is
`connect` **then** `signMessage` — two round trips, two app switches — on all
three. Every wallet also needs an established encrypted session before it signs
anything.

The good news is the other half: **sessions do not expire.** All three state it
explicitly. A session is invalidated only by an explicit disconnect, a wallet
keypair change, a network switch, or an `app_url` blocklisting — so the common
path carries no refresh hop.

```
Sign-in (all three):   [connect] → [signMessage] → done
Transaction, Phantom:  [connect if none] → [signTransaction] → app broadcasts
Transaction, others:   [connect if none] → [signAndSendTransaction] → done
```

So today's `phantom_dl_*` keys generalize to `wallet_dl_*` carrying: the wallet
key, a **step cursor**, the persisted shared secret, the session token, and the
pending intent. The callback's dispatch in studio-engine's
`phantom_callback.html.erb` becomes a step-machine advance rather than a single
`signIn` branch.

### 7. Every hop must carry its own `redirect_link`

**Found 2026-09-09 by a QA iPhone, then reproduced live on `accepted` by the
stub-wallet harness** — proof that the harness can see this class, and the
sharpest illustration in this document of why it exists.

**Corrected 2026-09-10.** A real iPhone on QA found this defect first: the task
`/tasks/resume-validates-journal-completeness` was filed at 17:06 MDT, and the
harness reproduced it on `accepted` at 20:14 MDT (`3f565729`). That proves the
harness can see the class; it was not the first to see it.

**SETTLED 2026-09-20 — THE GEM CARRIES THIS ALONE NOW.**
`/tasks/retire-wallet-resume-wrapper` raised the Gemfile floor past the release
that fixed it and DELETED the turf-side `walletOps.resume` wrapper this section
used to describe as live wiring. There is no app-side default any more: if hop
two carries a `redirect_link`, the gem put it there. Read the defect narrative
below as history — it is kept because it is the reason two of this document's
rules exist, not because any of it is still wired.

**The gem half, dated by the release that shipped it — never by the version the
lockfile holds.** A sentence naming the locked version is how this section went
stale twice: it named 0.9.3 as locked, and the lock moved on. solana-studio
journals `redirectLink` in `beginConnect`
(`solana-studio: app/assets/javascripts/solana_studio/redirect_provider.js#beginConnect`),
so `resume`'s `opts.redirectLink || journal.redirectLink` resolves from trip
state rather than from the caller; and its URL builders refuse a request without
one
(`solana-studio: app/assets/javascripts/solana_studio/wallet_transport.js#requireField`),
so a hop that somehow lost it now THROWS before anyone is asked to approve
anything, instead of stranding a user who already did. Both arrived in **0.9.3**:
one commit adds both (`5683561`, "Refuse a wallet request with nowhere to
return"), `v0.9.3` is the earliest tag containing it, and the published 0.9.2 gem
carries neither. The Gemfile floor is `>= 0.12.0` — raised for `Solana::Cosign`,
and well clear of 0.9.3 — so no resolve this Gemfile admits can produce a gem
without the fix. **The turf-side default was retired at floor `>= 0.12.0`.**

**Each clause above is asserted, not trusted.** `test/docs/workflow_citation_docs_test.rb`
reads this paragraph: the resolved gem must still journal the link and refuse a
request without it, the floor named here must be the Gemfile's floor, and that
floor must now sit **at or above** the release named here. That last comparison
used to run the other way, as a tripwire waiting for the floor to rise; it has
fired and been acted on, so it now guards the retirement instead. Drop the floor
below 0.9.3 and it goes red saying what is no longer there to cover for it. The
same test refuses any sentence in these two wallet documents that says what the
lock resolves, and refuses a turf-side default reappearing without this section
changing with it.

**The retirement was checked by MUTATION, not by a green run** (2026-09-20).
`e2e/stub_wallet_round_trip.spec.js` drives a cold two-hop session through the
app's own runner and judges the deeplink a wallet receives. With the wrapper
deleted it stays green — and with `beginConnect`'s journalled `redirectLink`
stripped from the served gem asset, it goes RED. Only the second run proves
anything: a green suite with a safety net still installed is equally consistent
with a gem that supplies the value and a gem that does not, which is exactly how
this defect survived its first suite.

Phantom documents `redirect_link` as **required** on `connect` and on
`signTransaction` alike (docs.phantom.com, provider-methods pages, fetched
2026-09-09). It is the only thing that tells a wallet where to send the answer.
A signing deeplink without one is not degraded — it is a dead end: the user
approves the transaction inside their wallet, and nothing comes back.

**THE DEFECT, FOR THE RECORD.** The two-hop machine above supplies
`redirect_link` on hop one and, in 0.9.2, dropped it on hop two.
`walletOps.resume` builds the signing hop as

```js
signingHop(provider, connected.journal, {
  redirectLink: opts.redirectLink || journal.redirectLink
})
```

and **neither side of that `||` existed in production**. `studio-engine`'s
`solana_sessions/phantom_callback.html.erb` — the page a wallet returns to —
calls `walletOps.resume(params, { navigate })` and passes no `redirectLink`. It
still does not, and that no longer matters: the journal is the side that
resolves, so the engine's silence is now harmless rather than fatal.
`solana-studio`'s `redirect_provider.beginConnect` journalled `dappSecretKey`,
`dappPublicKey` and `intent`, and no redirect link. `walletTransport`'s query
builder drops `undefined` values silently, so the parameter simply vanished.
Measured against solana-studio 0.9.2 + studio-engine 0.74.6: hop two's query
string was `[dapp_encryption_public_key, nonce, payload]`.

**Nothing caught it because the tests supplied the missing parameter
themselves.** solana-studio's own round-trip suite passes
`redirectLink: 'https://a.test/cb'` to `resume()`; this app's integration round
trip did the same and then stripped the query string at `?` before comparing the
hops. Both were green over a deeplink Phantom would have refused. That is the
class of defect `e2e/stub-wallet.js` exists to close: it judges the URL a wallet
RECEIVES against the vendor's own parameter table, and it answers only by
redirecting to the `redirect_link` the URL carries — so a missing one strands the
trip instead of failing an assertion.

**WHAT THE RETIRED WRAPPER DID, and why the breadth is the part worth
remembering.** From 2026-09-09 to 2026-09-20 this app defaulted the missing
parameter itself: it replaced `SolanaStudio.walletOps.resume` once, guarded by a
flag, and defaulted `redirectLink` to `window.location.origin +
window.location.pathname` — the URL the document was on, correct by construction
because `resume()` only runs on a page a wallet redirected to. Because it wrapped
the ONE function the callback document calls, it covered every intent rather than
just contest entry: the `username_rename` intent added by
`/tasks/migrate-account-wallet-flows` inherited a working hop two without a line
of its own. A per-intent default would have left the next flow to rediscover this
on a phone. It was written as a DEFAULT rather than an override precisely so that
the day the gem supplied its own value, retiring it would be a deletion and not a
bug hunt — which is how 2026-09-20 went.

`test/integration/phantom_callback_redirect_link_test.rb` carried the ENGINE half
of the retirement trigger, and its wrapper assertions went out with the wrapper —
so the file is now
`test/integration/phantom_callback_intent_registration_test.rb`, because what
survives in it is not about `redirect_link` at all. That surviving guard is the
composition that still matters, and it is the sharper of the two defects: the
`contest_entry` intent's handlers must reach the callback document, and must be
registered BEFORE studio-engine's callback script dispatches, because `resume()`
consumes the journal at `take()` before `requireHandler` — so an unregistered
intent loses the entry with nothing left to retry, after the user has already
approved it. Both of its order comparisons were anchored on the retired wrapper's
flag; they are now anchored on the registration call itself, which is what they
were always really measuring.

**The other two tiers went the same way**, and together with the file above they
are the whole test-side record of this retirement.
`test/lib/wallet_resume_redirect_link_js_test.rb` was DELETED: it lifted the
wrapper out of the partial and drove it, so the wrapper was its entire subject.
`test/views/contest_entry_intent_resume_wrapper_test.rb` is now
`test/views/contest_entry_intent_rendered_script_test.rb` — it renders the partial
and RUNS what came out, which is the one tier that can see an ERB comment
swallowing the script, and it now asserts the registration rather than the
default. It also asserts the partial leaves `walletOps.resume` ALONE, so a
host-side default creeping back reddens against the render and not only against a
grep.

---

## Per-wallet adapters

All three share **one encryption core**: an x25519 keypair per session,
Diffie-Hellman shared secret, `dapp_encryption_public_key` out,
`<wallet>_encryption_public_key` back, payloads encrypted with nacl.box. Solflare's
documented scheme matches Phantom's architecture almost line for line.

Which means the crypto already in `_phantom_deeplink.html.erb` and
`phantom_callback.html.erb` **is not Phantom-specific** — it is the shared half of
all three protocols. An adapter is mostly a base URL and a method table.

| Wallet | Base URL | connect | signIn | signMessage | signTransaction | signAndSend | browse |
|---|---|---|---|---|---|---|---|
| Phantom | `phantom.app/ul/v1/` | ✅ | ❌ *(undocumented)* | ✅ | ✅ | ⛔ **deprecated** | ✅ *(no `v1`)* |
| Solflare | `solflare.com/ul/v1/` | ✅ | ❌ | ✅ | ✅ | ✅ | ✅ |
| Backpack | `backpack.app/ul/v1/` | ✅ | ❌ | ✅ | ✅ | ✅ | ✅ *(path form contradictory)* |

**No wallet ships a documented `signIn` deeplink.** Phantom's 404s in its docs
and exists only in its official demo app — where the payload is base58
*plaintext*, not ciphertext, and the response key is `address` or `public_key`
(the demo defends both). **The app's current mobile sign-in depends on that
undocumented endpoint.** Retiring that dependency belongs in this epic.

Sources: [Phantom deeplinks](https://phantom.com/learn/blog/the-complete-guide-to-phantom-deeplinks) ·
[Solflare deeplinks](https://docs.solflare.com/solflare/technical/deeplinks) ·
[Solflare encryption](https://docs.solflare.com/solflare/technical/deeplinks/encryption) ·
[Backpack deeplinks](https://docs.backpack.app/)

**Verify during implementation**, do not trust this table alone: exact parameter
names per wallet, and whether Backpack ships `browse`. Vendor deeplink surfaces
change, and this table is a snapshot taken 2026-09-07.

---

## The three-tier mobile strategy

| Tier | Path | Covers | Work |
|---|---|---|---|
| 1 | Already inside a wallet's in-app browser → injected provider | **Every wallet** | None — works today |
| 2 | Redirect adapter (deeplink) | Phantom, Solflare, Backpack | The build |
| 3 | `browse` handoff — "Open in \<Wallet\>", which lands the user in tier 1 | Any wallet with a browse link | Small |

Tier 3 is the safety net. A wallet with no adapter still gets a working path by
being handed into its own browser, where the inline transport already works.

**Interim mitigation — SUPERSEDED, kept for the reasoning.** The first answer
was to guard `detect()` at the four unguarded call sites and tell mobile users to
open the page in their wallet's browser: tier 1 by hand, no new architecture,
crash stopped. All four have since been given a real mobile path
instead, so nothing is left holding the guard. The lesson that
outlived it: `requireInlineProvider()` is the honest refusal for a caller that
has NOT been taught the redirect transport, and it is a DEAD END rather than a
fix — the world-cup board sat behind one and turned every phone away politely.

---

## Scope: which flows

Enumerated from every `connect` / `signTransaction` call site.

### Must work on all platforms

Line numbers are deliberately omitted: they were wrong within a day of being
written. Each flow's state is what matters.

| Flow | Location | State |
|---|---|---|
| Contest entry — turf totals | `app/views/contests/_turf_totals_board.html.erb` | **migrated** — one `tmWalletOp('contest_entry')` (`/tasks/collapse-inline-entry-call-site`, then `/tasks/route-board-through-runner`) |
| Create contest | `app/views/contests/new.html.erb` | **migrated** — one `tmWalletOp('contest_create')` (`/tasks/migrate-remaining-entry-flows`) |
| Contest generator | `app/views/contests/generator.html.erb` | **migrated** — one `tmWalletOp('contest_bundle')` (`/tasks/migrate-remaining-entry-flows`) |
| Username rename | `app/views/shared/_alpine_factories.html.erb` | **migrated** — one `walletOps.run('username_rename')` (`/tasks/migrate-account-wallet-flows`); still spells out its own return address and cluster rather than calling `tmWalletOp`, whose card it cannot use. Its handoff watch is the runner's `window.tmWatchHandoff` (`/tasks/frozen-wallet-overlay-traps-user`) |
| Sign-in | `app/views/layouts/application.html.erb` | *mobile path exists, Phantom only, still on the undocumented `signIn` deeplink* |

**Wallet export is deliberately absent from this table.** It is not a flow
awaiting migration — it is the one flow that must NOT cross the redirect, for
reasons that are permanent rather than scheduling. It has its own section below.

**ONE CALL SITE IS NOW LITERALLY ONE LINE**, and the four things that used to be
retyped around it live in `app/views/shared/_wallet_op_runner.html.erb`
(`window.tmWalletOp`): the callback return address, the app identity, the
cluster, and the watch for a handoff to the wallet app that never happens. Each
of those was a defect in this epic; the return address lost a real user's entry
on QA after they had approved it.

**THE HANDOFF WATCH ARMS IN TWO HALVES, AT DIFFERENT MOMENTS.** The `pagehide`
listener is attached BEFORE `walletOps.run`, because the navigation it watches
for happens inside that call. The 2500ms timer starts only once `run` has
RESOLVED — `runRedirect` awaits `prepare()` and navigates second, so a timer
started before the call measures prepare's network round trips rather than the
OS app switch. Contest creation is the worst case: its prepare is a multipart
banner upload plus a rebuild POST. Armed early it produced two failures — a slow
but WORKING create painted "Your wallet app did not open" moments before Phantom
opened, and a create that genuinely FAILED had its real error card overwritten
2.5s later, deterministically, so the cause was never seen. A `run` that REJECTS
arms no timer at all: nothing was handed off, so nothing may claim the wallet
failed to open. `contests/_turf_totals_board` arrived at this shape inline and
now gets it from the runner like every other contest flow.

**THE WATCH ALSO ARMS THE WAY BACK** (`/tasks/frozen-wallet-overlay-traps-user`).
A hop that took used to end the watch, which left a trap: the user leaves for
the wallet, comes back without acting, and the page returns still wearing the
non-dismissible processing card, scroll-locked, with nothing watching. On the
redirect transport the wallet's answer only ever lands on the callback page, so
once the link has left, a user looking at this page again will get nothing more
here. `start()` therefore also listens for the return: `pageshow` with
`persisted` (a bfcache restore) or `visibilitychange` back to visible after the
page was hidden (an app switch that never unloaded it). Either one retires a
card still processing and calls the caller's `onStranded`, which re-enables its
buttons. A return during `prepare` does not count — the link has not left yet —
and the inline transport arms no watch at all, because its promise is still
live. `e2e/wallet_handoff_bfcache_return.spec.js` drives a real Chromium bfcache
restore; its header names the three switches that make one possible in this
lane.

**AND THE STRANDED LEG READS THE SAME STACK** (`/tasks/stranded-handoff-buries-card`).
The hop that never happens has the same blind spot the way back had: it used to
guard on `.visible` and paint through `error()`, both of which write through the
CURRENT card, so a celebration on top made it say nothing and leave a
non-dismissible processing card underneath. It now goes through the store's
`strand(message, title)`, which finds the live transaction card anywhere on the
stack and — unlike `retire()` — MARKS it rather than dropping it: state `error`,
the "Wallet Did Not Open" remedy, and `dismissible` true, so whatever the user
meets when the card above closes is something they can leave. A card the user is
already looking at reads exactly as it did before. `strand()` is a new method
rather than a widened `error()` because `error()` has 14 call sites in this app
and every one of them means "the card in front of the user".

**THE INLINE PATH IS NO LONGER A SECOND IMPLEMENTATION.** solana-studio 0.9.2
(PR #41) closed the three gaps that forced one: the inline path now takes the
same base58 wire bytes and converts them through the provider's own
`deserializeTransaction` / `serializeTransaction`
(`app/javascript/wallet_provider.js`), `expectedAccount` gives the wrong-wallet
check a home on both transports, and an intent declares `signOnly` so a
co-signed transaction is never handed to a wallet's broadcaster. Below 0.9.2 the
inline path throws from inside the wallet extension while `expectedAccount` is
ignored in silence. That was stated as a PATCH-level floor —
`gem "solana-studio", "~> 0.9", ">= 0.9.2"` — until 2026-09-20, when
`/tasks/retire-wallet-resume-wrapper` raised the pin to `~> 0.12` for
`Solana::Cosign`. §7 names the floor this app states today; the Gemfile's own
"PRIOR FLOORS, SUBSUMED RATHER THAN DELETED" note keeps this one, and a `~> 0.12`
pin admits none of the window it guarded.

**TWO SERVER CHANGES MADE THE LAST TWO FLOWS POSSIBLE**, and both are cases of
something the resume needed not surviving the page death:

- **The contest banner.** It used to ride the FINALIZE post as a File, which
  cannot be journalled. `#create` now stashes it as an unattached blob and binds
  the signed id to the `params_token`, so `#finalize` attaches it from a request
  carrying no file.
- **The bundle broadcast.** `contests/generator` used to `sendRawTransaction`
  in the BROWSER and POST only the signature — impossible on the callback
  document, which loads no solanaWeb3. `#generate_bundle` now builds with
  `admin_signs: false` and `#finalize_bundle` cosigns and broadcasts, which also
  puts the bundle behind the create_contest cosign guard (`Vault#create_contest_expectation`
  judged by `Solana::Cosign::Expectation`) for the first time.

Line numbers are omitted for the migrated rows on purpose: the call site is now
three lines of chrome around one `walletOps.run`, and the flow itself lives in a
registered intent partial — `app/views/shared/_contest_entry_intent.html.erb`,
`_contest_create_intent.html.erb` and `_username_rename_intent.html.erb` — all
rendered from the layout so every one of them exists on the callback document.

### Wallet export cannot cross the redirect

`app/views/wallet_exports/show.html.erb` — **inline only, and staying that way**
(`/tasks/migrate-account-wallet-flows`, measured against solana-studio 0.9.2).

1. **walletOps cannot express it.** Every hop it takes is a *transaction* hop:
   `requireWireTransaction` refuses an intent whose `prepare` returns no base58
   transaction, `signingHop` reaches only `beginSignTransaction` /
   `beginSignAndSendTransaction`, and `resume` knows only the steps `connect`,
   `signTransaction`, `signAndSendTransaction`. Prove-custody signs a **message**.
   The redirect provider *does* ship `beginSignMessage` / `completeSignMessage`
   (sign-in uses them), so the capability is real one layer down and simply
   unreachable from an intent.
2. **A gem that grew that hop still could not carry this one.** Per §4 the journal
   holds `ctx` and `state` in `localStorage` for ten minutes. The message this
   flow signs is `WalletExportsController.prove_message`, which interpolates
   `Token: <the URL token>` — and that token is the entire auth boundary for
   `GET /wallet_exports/:token`, the page that renders the decrypted private key.
   Journalling the message parks a key-bearing credential on disk.
3. **The far side has session replay ON.** `complete` would run on
   `/auth/phantom/callback` and POST to the export page's `/complete` — a URL
   containing that token — from a document where
   `ApplicationHelper#session_replay_active?` is **true**, because only
   `WalletExportsController` sets `@suppress_session_replay`. That streams the
   token to LogRocket, the exact leak `harden_secret_response` closed
   (Lazarus audit #2).

**The mobile path is the wallet app's own browser, and it is the only one.** Open
the export page there: a provider is injected and the inline path works
unchanged. `requireInlineProvider` throws `noWalletMessage`, which tells a phone
user exactly that.

**Unsupported by design, not deferred:** on 2026-09-10 Mr. McRitchie decided to
drop the mobile-browser transport for wallet export
(`/tasks/wallet-export-mobile-transport` records it). The fix it would have
needed — a transport that never persists the challenge, such as a server-held
pending-signature row reached by an opaque slug the way contest entry uses
`ptx_slug` — is declined, not queued. The three reasons above are why the
decision is safe; read them before proposing a transport again.

### Desktop-only is a legitimate answer — SHIPPED (`gate-admin-flows-desktop-only`)

An admin signing a 2-of-3 vault operation from a phone is not a use case. These
four declare `inline` only and answer with an honest desktop-required message
under the same capability gate as everything else — which is the point: one
mechanism handles both the supported and the unsupported case.

The gate is `window.walletProvider.requireDesktop()`, in
`app/javascript/wallet_provider.js` — a third member beside `requireProvider`
and `noWalletMessage`, mirrored into the layout's inlined stub. Its sentence
comes from `desktopOnlyMessage()`, so the painted reason and the thrown reason
cannot drift.

| Flow | Gate | Painted ahead of the click? |
|---|---|---|
| Vault init | `app/views/admin/vault_init/show.html.erb` | yes — owns its view |
| Vault state | `app/views/admin/vault_state/show.html.erb` | yes — owns its view |
| 2-of-3 cosign | `app/javascript/cosign.js` | yes — via `admin/pending_transactions` |
| Lock / conclude contest | `app/javascript/lock_contest.js` | **no** — see below |

**It PAINTS, not just throws.** Each of these pages makes the operator do real
work before the signature: vault_state wants a pause reason logged on-chain and
then a `confirm()` naming the network; vault_init wants four pubkeys and a
threshold. Learning "your device cannot do this" after all of that is the moment
somebody starts hunting for a workaround. `shared/_wallet_desktop_only_notice`
renders hidden; its `desktop-only-notice` controller (static, so connected as the
page loads) reveals it on a phone and disables every
`[data-desktop-only-action]` button; the click-time throw stays as the backstop.

**Lock / conclude is the exception, and it is structural.** Its buttons live in
`app/views/contests/**` — the contest header, the show page, the turf-totals
leaderboard — so no single view owns the flow and there is nowhere to paint. Its
whole declaration is the click-time refusal. If those buttons ever consolidate
into one partial, it should adopt the notice too.

**The gate asks about the DEVICE only — do not "tidy" it into
`requireProvider()`.** These callers sign through `window.solana`, while
`detect()` reads `window.phantom.solana`. A legacy Phantom injecting only the
former is a desktop that CAN sign and that a composed gate would refuse, telling
the operator to install an extension they already have.
`e2e/cosign_fresh_transaction.spec.js` stubs exactly that browser and goes red on
the composed version — verified, not asserted. The wallet question stays where it
already was, at each call site's own `isPhantom` check.

Evidence: `test/lib/wallet_desktop_only_js_test.rb` (copy + device rules),
`test/integration/wallet_stub_parity_test.rb` (stub mirrors the module),
`test/views/admin_desktop_only_notice_test.rb` (markup), and
`e2e/admin_desktop_only.spec.js` (the only tier that can see the notice paint,
the buttons disable, and a desktop stay untouched).

`app/javascript/solana_stores.js:272` already guards correctly
(`!provider || !provider.connect`) and degrades cleanly. It needs no change.

---

## Cross-gem sequencing — the real risk

| Repo | Owns | Constraint |
|---|---|---|
| `turf-monster` | Call sites, the blocking SRI-pinned tweetnacl tag | Pins both gems' floors in its `Gemfile`, each with a note saying why it moved |
| `solana-studio` | `startPhantomDeepLink`, the wallet picker | Rails::Engine, joins the view lookup path |
| `studio-engine` | **The callback view** — its dispatch: `walletOps.resume` first, then the legacy `phantom_dl_step` branch | Where the resume contract lives |

The callback lives in the engine and the deeplink lives in solana-studio, so any
change to the resume contract must land in **both gems before turf-monster can
use it**, with a floor bump. The Gemfile's floor notes record several rounds of
silent failure from exactly this shape of drift.

**Freeze and version the journal format before anything ships.** A `wallet_dl_v`
field in the journal, checked by the callback, means an old callback meeting a new
journal fails loudly instead of decrypting garbage. That single field is the
cheapest insurance in the design.

---

## Phasing

| Phase | Work | Proves |
|---|---|---|
| **0** *(optional, ~1 day)* | Guard `detect()`; capability-gated messaging; tier-3 handoff copy | Stops the crash today |
| **1** | Encryption core + `walletOps` + all three adapters, wired to **contest entry only** | The transport abstraction, end to end, on the flow that is bleeding |
| **2** | Migrate the remaining user-facing flows; ~~admin flows get desktop-only messaging~~ (**done** — `gate-admin-flows-desktop-only`) | Mobile parity |
| **2a** | ~~Turf-totals fork collapsed~~ (**done** — `collapse-inline-entry-call-site`); ~~world cup survivor entry, create contest, contest generator~~ (**done** — `migrate-remaining-entry-flows`) | Every contest flow on one call site |
| **2b** | ~~Username rename~~ (**done** — `migrate-account-wallet-flows`); wallet export ruled **permanently out** (signs a key-bearing message — see above); retire the undocumented `signIn` deeplink | The rest of phase 2 |
| **3** *(optional)* | Android Mobile Wallet Adapter — evaluated 2026-09-10; deferral until Android's share is measured is recommended, pending ratification ([WALLET_ADAPTER_EVALUATION.md](WALLET_ADAPTER_EVALUATION.md)) | Better Android UX — no page destruction |

Phase 1 covering all three wallets was chosen deliberately: they share the
encryption core, so adapters two and three are largely a base URL and a method
table, and it fixes the Solflare/Backpack mobile dead end in the same pass.

Android MWA is intent-based and does **not** destroy the page, so it is a strictly
nicer transport — but it is Android-only and a much heavier dependency. The
universal-link adapters cover iOS and Android on one code path, which is why they
come first.

---

## Open questions

1. Exact per-wallet parameter names — verify against each vendor's live docs at
   implementation time.
2. Does Backpack ship a `browse` method? Not listed on its provider-methods index.
3. ~~Session lifetime per wallet.~~ **Answered:** sessions never expire on any of
   the three. No refresh hop is needed.
4. **Backpack documents no devnet cluster.** Its `cluster` parameter documents
   only mainnet-beta and an Eclipse chain id; devnet and testnet appear nowhere
   in its corpus. turf-monster tests on devnet, so this may block QA of the
   Backpack adapter entirely — resolve before committing to that lane.
5. **Backpack's connect response key is ambiguous.** Its encryption page says
   `wallet_encryption_public_key`; its connect page says `wallet_xxx`, which
   reads as an unresolved placeholder. Needs a device test.
6. Backpack documents **no custom URI scheme** — universal links only. Unlike
   Phantom, there is no scheme fallback.
7. How many real users are affected? Searching LogRocket sessions for
   `provider.connect` gives the distinct-user count, which should size phase 1's
   urgency against the rest of the backlog.

<!-- citation-guard: enforced -->

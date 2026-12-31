# The operator's wallet drill

Mr. McRitchie runs this with his own Phantom, on QA (devnet). It takes about
ten minutes when the seats in "Before the drill" are in place. It proves the
things only a real wallet can prove: that Phantom signs what the server built,
that the server sends it, and that the page says what happened.

What each state means, and how the server judges a transaction, is in
`docs/SOLANA.md`, "The operator's vault actions". This page is the checklist.

- **QA:** `https://qa.turfmonster.media` (app `turf-monster-qa`, devnet).
- **Browser:** desktop Chrome with the Phantom extension. The vault pages
  refuse a phone.
- **Sign in** to QA as an admin.

## Before the drill: who holds which seat

The page asks Phantom for a wallet that the cluster's `VaultState` seats. Read
the seats on the page itself: `/admin/vault_state`, "Vault details", "Signers".

| Role | QA (devnet) | Production (mainnet) |
|---|---|---|
| Server key. Signs at the build; no prompt. | `2eGs8G3wzhEeNQQU2Q86BmmA2xTpDbMMae3Y1bvpZfx9` | `4S39sKHHPV8GPjUif9noN9gdsAFGs9WASuGxs7B9s5CY` |
| First Phantom wallet ("Cosigner (Phantom wallet)") | Drill wallet A (see below) | `7ZDJp7FUHhuceAqcW9CHe81hCiaMTjgWAXfprBM59Tcr`, "Alex, Phantom account 1" |
| Second Phantom wallet ("Second cosigner"), unpause only | Drill wallet B (see below) | `3Qj4v9qjhXgkru6zCRCErRVhy8Q6qU3NrNpvpXLTZboA`, "Alex, second wallet" (the page's default), or `9gACbzsCLmkYF9Yx1EBGmwMvvyfuTquJ6qs8QsoQvHXf`, "Alex, Phantom account 2" |

Sources: `config/signer_roster.yml`, `Solana::Config::MAINNET_MULTISIG_COSIGNER`,
`docs/qa-signing-key-rotation.md`.

**QA has no wallet of his today.** The devnet `VaultState` seats three keys,
and agents hold all three: `2eGs…` (the QA server key), `8UwJ…`
(`solana.mack.agent`) and `BVQH…` (`solana.turf.governance.devnet`). Slots 4
and 5 are empty (`docs/qa-signing-key-rotation.md`, read 2026-10-24). His
mainnet wallets were taken off devnet on purpose, so that no key signs on both
clusters. So the vault steps below cannot run on QA until two devnet-only
Phantom accounts of his are seated:

1. He makes two new accounts in Phantom and names them, for example "Devnet
   drill A" and "Devnet drill B". Each needs a little devnet SOL only if it
   will also play as a user in Part B; the vault steps cost it nothing (the
   server key pays the fee).
2. An agent seats both in slots 4 and 5 (`update_signers` on devnet, signed
   by the three agent keys; the two-step recipe is in
   `docs/qa-signing-key-rotation.md`), adds both to QA's
   `SOLANA_MULTISIG_SIGNERS`, and adds both to `config/signer_roster.yml` as
   `holder: alex`, `clusters: [devnet]`, so the unpause form offers them by
   name.
3. Check: `/admin/vault_state` on QA lists five signers, and both dropdowns
   offer the two drill wallets.

Write the two addresses here when they exist:

- Drill wallet A: `____________________________________________`
- Drill wallet B: `____________________________________________`

Do not use `7ZDJ…`, `9gAC…` or `3Qj4…` on QA.

## Part A: the vault brake, on QA (about 6 minutes)

Page: `https://qa.turfmonster.media/admin/vault_state`. The header reads
"Vault State" with `devnet` beside it. Keep the browser's developer tools open
on the Network tab for steps 3 and 4.

Every result appears in two places: the status line beside the button, and
the panel under the form, which shows one badge, the message, the signature
and what happens next.

### 1. Pause (one Phantom signature)

1. The card shows the green badge "ACTIVE". If it shows "PAUSED", do step 2
   first.
2. Type a reason, for example `drill`. Choose Drill wallet A in "Cosigner
   (Phantom wallet)". Select the same account in Phantom.
3. Click **Connect Phantom + PAUSE**. Accept the browser's "About to PAUSE the
   vault on DEVNET" box.
4. The status line reads "Building transaction…", "Connecting Phantom…",
   "Awaiting Phantom signature…". Phantom opens once. Approve.
5. The status line reads "Sending through the server…". The panel appears.

**Expect:** the yellow badge "SENT, UNCONFIRMED" for a few seconds, then the
green badge "CONFIRMED" and "CONFIRMED on chain.", then "Vault paused —
reloading…". After the reload the card shows the red badge "PAUSED" and the
form is "Unpause Vault".

**What a failure looks like:**

| You see | It means | Do |
|---|---|---|
| `Error: Connected Phantom (…) ≠ cosigner (…)` | Phantom is on another account. Nothing was signed. | Select the wallet in Phantom, click again. |
| `Error: Signature verification failed`, or the red badge "NOT SENT" with "That transaction is not the one this server built, so it was NOT SENT. Build it again." | Phantom did not sign the message the server built (it changed it, or signed something else). The brake fails closed: nothing left the server. | Stop. This is the fault the drill exists to find. Note the wallet and Phantom version, and report it. |
| Red badge "NOT SENT" with "The program refused this transaction in simulation." and an "Error" row | The program refused it, for example `Unauthorized`: the wallet is not seated on this cluster. Nothing left the server. | Read the error row. Check the seats. |
| Yellow badge "SEND UNCLEAR" | The node gave no clean answer, or did not answer the send in 8 seconds. The transaction may be on its way. The page keeps reading the chain. At the next read, about two seconds later, the badge changes to "SENT, UNCONFIRMED" when the chain has no record yet. That badge does not prove the send left: the message under it is the fact. | Wait. It becomes CONFIRMED, or after 30 seconds the page says so and gives the button back. |
| Yellow badge "STATUS UNREAD" | The RPC provider did not answer a read. It says nothing about the transaction. | Wait, or reload to read the vault itself. |
| `Error: The RPC provider did not answer in 8 seconds, so nothing was built and nothing was sent. Try again now.` | The build could not read the chain. Nothing exists to sign. | Click again. |
| Red badge "FAILED ON CHAIN" | It landed and the program returned an error, named in the "Error" row. The vault did not change. | Read the error row. |

Whatever the provider does, the relay answers within 12 seconds. A page that
shows nothing for longer than that after "Sending through the server…" is a
defect: report it.

### 2. Unpause (three signatures)

The vault is paused. Unpause needs three vault signatures, in this order:

| # | Who | How | What the page shows after it |
|---|---|---|---|
| 1 | The server key (`2eGs…` on QA) | It signs when the page builds the transaction. No prompt. | "Building transaction…", then "Connecting Phantom…" |
| 2 | Drill wallet A, the "Cosigner (Phantom wallet)" | Phantom prompt 1 | "Approve in Phantom as AAAA…AAAA (1 of 2)" while the prompt is open. After he approves: "Switch Phantom to BBBB…BBBB, then approve." |
| 3 | Drill wallet B, the "Second cosigner" | He switches the account inside Phantom; prompt 2 opens | "Approve in Phantom as BBBB…BBBB (2 of 2)" while the prompt is open. After he approves: "Sending through the server…" |

Steps:

1. The form reads "Unpause needs 3 vault signatures; pause needs 2." Choose
   Drill wallet A as "Cosigner (Phantom wallet)" and Drill wallet B as
   "Second cosigner (3 signatures required)". Select wallet A in Phantom.
2. Click **Connect Phantom + Unpause**.
3. Approve prompt 1 as wallet A.
4. Open Phantom, switch to wallet B. If Phantom asks to connect wallet B to
   the site, allow it. Approve prompt 2. **Be quick: finish both approvals
   within about one minute of the click.** The page waits up to three minutes
   for the switch, but the transaction's blockhash lives only about a minute,
   and a transaction signed after that cannot land.

**Expect:** "SENT, UNCONFIRMED", then "CONFIRMED", then "Vault unpaused —
reloading…". After the reload the card shows "ACTIVE".

**What a failure looks like:**

| You see | It means |
|---|---|
| "No second signer is available — unpause needs 3 vault signatures …" and a disabled button | The configured set offers no second wallet. Fix the seats; nothing can be signed. |
| `Error: Timed out waiting for Phantom to switch to …` | Wallet B was not selected in three minutes. Nothing was sent. Click again. |
| `Error: Phantom returned no signature for …` | The account selected in Phantom was not the one asked for. Nothing was sent. Click again. |
| "SEND UNCLEAR", "The node says the blockhash is too old, so the transaction was most likely not sent." | More than about a minute passed between the click and the second approval. The vault is still paused. The page reads the chain and gives the button back after 30 seconds. Click again and finish both approvals inside a minute. |
| "NOT SENT", "That build is too old to send…" | More than five minutes passed between the click and the second approval. Click again and sign promptly. |
| Any badge from the table in step 1 | The same meaning. |

### 3. The same relay posted twice gives one transaction

1. In the Network tab, tick "Preserve log". The page reloads less than a
   second after CONFIRMED, and without the tick Chrome clears the list.
2. Pause again (step 1).
3. In the Network tab find the request named `relay` (`POST
   /admin/vault_state/relay`). Note the `tx_signature` in its response.
4. Right-click it and choose "Replay XHR". Do this within five minutes of the
   click in step 2; after that the answer is NOT SENT, "That build is too old
   to send", with no signature.

**Expect:** the second response carries the same `tx_signature`. Its state is
"confirmed" when the first has landed, and nothing was sent again; otherwise
the same bytes were sent again, which the chain counts once. The vault page
shows one pause.

**A failure looks like:** a second response with a different `tx_signature`.
That would be a second transaction. Report it.

Leave the vault paused for step 5, or unpause it now (step 2).

### 4. A ticket older than five minutes is refused

1. With the vault ACTIVE, click **Connect Phantom + PAUSE** and accept the box.
2. When Phantom opens, do nothing for a little over five minutes.
3. Approve.

**Expect:** the red badge "NOT SENT" with "That build is too old to send, so
it was NOT SENT. Build it again and sign promptly." and "Nothing left the
server. You can build and sign again now." The vault is still ACTIVE after a
reload.

The page stops there, because NOT SENT is final, so it never asks for the
status of that ticket. The status endpoint
(`POST /admin/vault_state/relay_status` with the same `relay_ticket`) answers
"expired", "NEVER LANDED", once the chain's finalized height has passed the
ticket's last valid height. Tests hold that
(`test/services/solana/operator_relay_test.rb`); it is not a step of this
drill.

**A failure looks like:** anything but NOT SENT. A stale build that is sent
is a defect.

### 5. Pausing a vault that is already paused

The drill plan expected "NOT SENT with the program's error" here. That is not
what the program does: `pause` sets the flag and does not check it
(turf-vault `programs/turf_vault/src/instructions/pause.rs`), so a second
pause is not an error on chain. What he can see:

1. With the vault PAUSED and the page reloaded, there is no pause button. The
   form is "Unpause Vault".
2. In a second tab that was opened while the vault was ACTIVE and not
   reloaded since, click **Connect Phantom + PAUSE**.

**Expect:** `Error: Vault is already paused` in the status line, before
Phantom opens. The app refused at the build. Nothing was built, signed or
sent, and the panel does not appear.

If the second tab's build happens before the first pause lands, the second
pause is sent and reads CONFIRMED. It changes nothing. The page says the same
of a re-signed pause: "if both land, the second has no further effect."

The "NOT SENT" state with a program error is real and is covered by a browser
test on a staged chain (`e2e/admin_vault_server_broadcast.spec.js`). A healthy
drill cannot produce it.

Finish Part A with the vault ACTIVE (step 2).

## Part B: a username rename with Phantom, on QA (about 2 minutes)

He signs in to QA as a Phantom user (not the admin's email session, unless
that account has a Phantom wallet connected). The account must have entered a
contest; otherwise the card reads "Enter Contest First".

1. Open `https://qa.turfmonster.media/account`. Click **Change username**.
2. The modal "Change Username" reads "Your username is stored on-chain.
   Saving opens your wallet to sign." Type a new name (3 to 30 letters,
   numbers, `-` or `_`). The button changes from "Saved" to "Save". Click
   **Save**.
3. The button reads "Saving…", then "Approve in your wallet…". Phantom opens
   once. Approve.
4. The button reads "Confirming…".

**Expect:** the card "Great Username". The new name shows on `/account` after
a reload.

**What a failure looks like:**

| You see | It means |
|---|---|
| "Signature rejected" | He declined in Phantom. Nothing was sent. |
| "That transaction did not match your rename, so it was not sent. Please start the rename again." | Phantom returned bytes that are not the rename the server built. Nothing was sent. Report it, as in Part A. |
| "Solana refused this rename, so your name did not change. Please try again." | The program refused it, or it failed on chain. |
| "Solana is busy right now. Please try again in a moment." | The RPC provider did not answer. Nothing was sent. |
| "Your rename is still confirming on Solana. Your new name will appear once it lands, so there is no need to try again." | No final answer after 90 seconds. Wait, then reload. |
| "Your last rename is still confirming on Solana. Please try again in a few minutes." | He clicked Save again while the first could still land. Wait five minutes. |

## Part C: a Phantom cash-out (production only)

This part cannot run on QA. Coinbase has no test network for cash-outs, and
`ENABLE_CDP_RAMP` is off on QA (`docs/CDP_RAMP_INTEGRATION.md`, sections 2 and
15). On QA the "Cash out with Coinbase" card is absent from `/wallet`; that is
the check. Run it on production with a small real amount ($0.99 is the
minimum), from a Phantom user's account that holds the USDC, with a Coinbase
account that has a linked bank. It is not part of the ten minutes.

1. Open `https://turfmonster.media/wallet`. Under "Cash out with Coinbase",
   click **Cash out**, then **Continue to Coinbase**.
2. Coinbase opens in a new tab. Pick the amount and the payout method there
   and choose its "Cash out now". The Turf tab reads "Finish setting up in the
   Coinbase tab".
3. Back on Turf ("Welcome back — almost done"), the modal reads "Send your
   USDC to Coinbase" with "Time left to send". The window is 30 minutes.
4. **Let one send lapse.** Click **Send with Phantom**. When Phantom opens,
   wait a little over five minutes, then approve. The transfer's blockhash is
   too old by then, so it cannot land.
   - The page reads "Preparing the transfer...", "Approve the transfer in
     your wallet...", "Sending USDC to Coinbase...", "Waiting for Solana
     confirmation...".
   - It then reads "The transfer was not sent in time, so no USDC was sent.
     Please start the cash-out again.", or, while the server cannot yet prove
     the lapse, "Your transfer is still confirming on Solana. Please do not
     send it again: this cash-out updates on its own once the transfer lands."
     In the second case wait a few minutes and reload the page.
   - Clicking too early answers "Your cash-out is still being confirmed on
     Solana. Give it a few minutes before trying again." That is correct: the
     server will not build a second transfer while the first could still
     land.
5. **Retry from the page.** Click **Send with Phantom** again and approve at
   once.

**Expect:** "Finishing your cash-out…", then "Cash-out complete!" and
"Coinbase received your USDC." One transfer left the wallet, not two: check
the wallet's history in Phantom.

**What a failure looks like:**

| You see | It means |
|---|---|
| Two USDC transfers in Phantom's history | The lapsed send landed after all and a second was built. This is the fault the retry rule exists to prevent. Report it with both signatures. |
| "That transaction didn't match your cash-out, so it wasn't signed. Please start the cash-out again." | Phantom returned bytes that are not the transfer the server built. Nothing was sent. |
| "The transfer failed on Solana, so no USDC was sent. Please start the cash-out again." | It landed and failed. Retry; the third such failure closes the cash-out. |
| "The 30-minute send window for this cash-out has closed." | Start a new cash-out. |
| "Wrong wallet connected. Switch Phantom to …" | Phantom is on another account. |

## Then on mainnet

Only these two, on `https://turfmonster.media/admin/vault_state`. The header
must read `mainnet-beta`. Choose a quiet time: between the two steps every
paid and token-funded entry is refused.

1. **Pause.** As Part A step 1. Cosigner `7ZDJ…` ("Alex, Phantom account 1").
   Two signatures: the server key `4S39…` at the build, and one Phantom
   prompt. Expect CONFIRMED, then the red badge "PAUSED".
2. **Unpause.** As Part A step 2. Three signatures, in order: the server key
   `4S39…` at the build; `7ZDJ…` at prompt 1; then the "Second cosigner" at
   prompt 2, `3Qj4…` ("Alex, second wallet") by default, or `9gAC…` ("Alex,
   Phantom account 2"), which is in the same Phantom as `7ZDJ…` and is the
   quicker switch. Expect CONFIRMED, then the green badge "ACTIVE".

**Before step 1,** read "Vault details", "Signers" on the page. It must list
`7ZDJ…` and the second wallet he will use, and he must be able to open both
in Phantom now. Do not pause mainnet for a drill without both: the pause
takes one of his wallets, and lifting it takes two.

The two approvals of an unpause must both happen within about one minute of
the click, because the transaction's blockhash lives only that long. A slower
unpause is not sent or cannot land ("SEND UNCLEAR", "the blockhash is too
old"); the vault stays paused, and he clicks again. What each state on the
page means: `RUNBOOK.md`, "Solana RPC Errors",
"Emergency pause", and `docs/SOLANA.md`, "The operator's vault actions".

const { test, expect } = require("@playwright/test");
const { watchBrowserRpc } = require("./no_browser_rpc.js");

// [e2e] The Phantom cash-out: the page signs, the SERVER cosigns, broadcasts
// and confirms, and the page makes no Solana RPC call of its own.
//
// WHY A BROWSER IS THE ONLY WITNESS. Since phantom-cashout-needs-sol the wire
// carries TWO signer slots — the admin as fee payer and the player as transfer
// authority — and Phantom only ever fills the second. Two things follow that
// no server-side tier can reach:
//
//   · `Transaction.serialize()` THROWS when a required signature slot is empty.
//     The page must pass `{ requireAllSignatures: false }`, and there is no
//     String assertion that can tell the two calls apart — the source looks
//     fine either way, and the failure is a rejected promise in the wallet step.
//     Here it is decisive: with a plain serialize() the flow dies before the
//     cosign POST, so the cosign assertion below simply never sees its request.
//   · THE PAGE MUST NOT BROADCAST. It used to take the cosigned bytes back and
//     send them through a web3.js Connection on the endpoint the layout handed
//     it. On mainnet that endpoint answers 403 to a browser, so a cash-out was
//     signed twice, claimed on the server, and never sent. This spec answers
//     the way mainnet does (e2e/no_browser_rpc.js) — and, to make the old
//     behaviour reachable, the cosign stub below still RETURNS a `signed_tx`
//     the real server no longer sends. A page that reaches for the cluster is
//     refused and recorded; the assertion is that nothing was recorded.
//
// Phantom is stubbed (a real signature needs the extension) and it returns the
// transaction unsigned, which is the harsher case: EVERY signer slot is empty,
// so a serialize() that demanded complete signatures could not possibly pass.
// The server halves are covered by test/services/solana/vault_offramp_fee_payer_test.rb
// and test/controllers/cdp/offramp_sends_controller_test.rb.
//
// No seed data: every request this flow makes is intercepted, so the spec owns
// its own fixtures and asserts nothing about the database.

test.describe("Phantom cash-out", () => {
  test("hands the signed wire to the server and makes no RPC call @smoke", async ({ page }) => {
    await page.addInitScript(() => {
      window.__cashoutWallet = null;
      window.solana = {
        isPhantom: true,
        get publicKey() {
          return { toBase58: () => window.__cashoutWallet };
        },
        connect: async () => ({ publicKey: { toBase58: () => window.__cashoutWallet } }),
        // Returns the transaction UNSIGNED — see the header. This is what makes
        // the serialize() call the thing under test.
        signTransaction: async (tx) => tx
      };
    });
    // NB: the network-intent stub is installed AFTER the page loads, not here —
    // an app module defines it, and an addInitScript value is set before that
    // runs and would simply be overwritten. The real
    // confirmSolanaNetworkIntent awaits a modal the spec never clicks, which
    // would hang the flow rather than fail it. window.authedFetch is left ALONE
    // on purpose: it passes non-401/429 responses straight through, and every
    // response here is a fulfilled 200.

    const refused = await watchBrowserRpc(page);
    await page.goto("/");

    // 1. The module parsed and installed its global. No server-side tier can
    //    tell a loaded script from one that threw on import.
    const installed = await page.evaluate(() => typeof window.buildAndSendOfframpUsdcTransfer);
    expect(installed).toBe("function");

    // Two DISTINCT real wires, built with the page's own web3.js: the one the
    // server "prepared" (house as fee payer, every slot empty) and the one the
    // cosign stub "returns" (see the header: the real server returns none).
    const fixture = await page.evaluate(() => {
      const build = () => {
        const house = solanaWeb3.Keypair.generate();
        const wallet = solanaWeb3.Keypair.generate();
        const tx = new solanaWeb3.Transaction();
        tx.recentBlockhash = solanaWeb3.Keypair.generate().publicKey.toBase58();
        tx.feePayer = house.publicKey;
        tx.add(
          new solanaWeb3.TransactionInstruction({
            keys: [{ pubkey: wallet.publicKey, isSigner: true, isWritable: false }],
            programId: solanaWeb3.SystemProgram.programId,
            data: new Uint8Array([1, 2, 3])
          })
        );
        const bytes = tx.serialize({ requireAllSignatures: false, verifySignatures: false });
        return {
          wallet: wallet.publicKey.toBase58(),
          b64: btoa(String.fromCharCode.apply(null, new Uint8Array(bytes)))
        };
      };
      const prepared = build();
      const cosigned = build();
      window.__cashoutWallet = prepared.wallet;
      // Installed here so they win over the app's own definitions.
      window.confirmSolanaNetworkIntent = async () => true;
      // Poll fast; the default two-second beat is for people, not specs.
      window.tmOfframpPollIntervalMs = 20;
      return { prepared: prepared.b64, cosigned: cosigned.b64, wallet: prepared.wallet };
    });
    expect(fixture.prepared).not.toBe(fixture.cosigned);

    const order = [];
    const cosignBodies = [];
    const statusBodies = [];

    await page.route("**/cdp/offramp/prepare_send", async (route) => {
      order.push("prepare");
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({
          serialized_tx: fixture.prepared,
          wallet_address: fixture.wallet,
          destination_token_account: "DestinationTokenAccount1111111111111111111",
          amount_base_units: 19000000
        })
      });
    });

    await page.route("**/cdp/offramp/cosign_send", async (route) => {
      order.push("cosign");
      cosignBodies.push(route.request().postDataJSON());
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({
          ok: true,
          status: "sending",
          state: "pending",
          broadcast: "sent",
          // NOT part of the server's answer any more. Left in so a page that
          // still broadcasts has bytes to broadcast, and is caught doing it.
          signed_tx: fixture.cosigned,
          tx_signature: "HouseCosignedSignature111",
          wallet_address: fixture.wallet
        })
      });
    });

    // The server's reading of the chain: pending once, then confirmed.
    await page.route("**/cdp/offramp/send_status", async (route) => {
      order.push("status");
      statusBodies.push(route.request().postDataJSON());
      const state = statusBodies.length < 2 ? "pending" : "confirmed";
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ ok: true, state: state, tx_signature: "HouseCosignedSignature111" })
      });
    });

    let reportedSent = 0;
    await page.route("**/cdp/offramp/sent", async (route) => {
      reportedSent += 1;
      await route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({ ok: true }) });
    });

    const outcome = await page.evaluate(async () => {
      try {
        return { signature: await window.buildAndSendOfframpUsdcTransfer({ partnerUserRef: "tm-cashout-probe" }) };
      } catch (e) {
        return { error: String((e && e.message) || e) };
      }
    });

    // 1. THE PAGE MADE NO SOLANA RPC CALL. Asserted first: on the old page this
    //    is the line that fails, naming `sendTransaction` to the cluster.
    expect(refused, "the cash-out page reached for a Solana RPC endpoint").toEqual([]);
    expect(outcome.error, "the cash-out did not complete").toBeUndefined();

    // 2. The cosign hop happened at all — which it cannot if the page serialized
    //    the Phantom-signed wire with a plain serialize(): that throws on the
    //    empty house slot and the flow dies before this request is ever made.
    expect(cosignBodies.length).toBe(1);
    expect(cosignBodies[0].partner_user_ref).toBe("tm-cashout-probe");
    expect(typeof cosignBodies[0].signed_tx).toBe("string");
    expect(cosignBodies[0].signed_tx.length).toBeGreaterThan(0);

    // 3. Confirmation is the server's word: asked until it stops saying pending.
    expect(statusBodies.length).toBe(2);
    expect(statusBodies[0]).toEqual({ partner_user_ref: "tm-cashout-probe" });
    expect(order).toEqual(["prepare", "cosign", "status", "status"]);

    // 4. No separate "I sent it" report: the server sent it and knows.
    expect(reportedSent).toBe(0);

    expect(outcome.signature).toBe("HouseCosignedSignature111");
  });

  test("a failed or expired send surfaces the server's sentence, and a slow one says do not resend", async ({ page }) => {
    await page.addInitScript(() => {
      window.solana = {
        isPhantom: true,
        get publicKey() {
          return { toBase58: () => window.__cashoutWallet };
        },
        connect: async () => ({ publicKey: { toBase58: () => window.__cashoutWallet } }),
        signTransaction: async (tx) => tx
      };
    });
    const refused = await watchBrowserRpc(page);
    await page.goto("/");
    await expect.poll(() => page.evaluate(() => typeof window.buildAndSendOfframpUsdcTransfer)).toBe("function");

    const fixture = await page.evaluate(() => {
      const house = solanaWeb3.Keypair.generate();
      const wallet = solanaWeb3.Keypair.generate();
      const tx = new solanaWeb3.Transaction();
      tx.recentBlockhash = solanaWeb3.Keypair.generate().publicKey.toBase58();
      tx.feePayer = house.publicKey;
      tx.add(
        new solanaWeb3.TransactionInstruction({
          keys: [{ pubkey: wallet.publicKey, isSigner: true, isWritable: false }],
          programId: solanaWeb3.SystemProgram.programId,
          data: new Uint8Array([1, 2, 3])
        })
      );
      const bytes = tx.serialize({ requireAllSignatures: false, verifySignatures: false });
      window.__cashoutWallet = wallet.publicKey.toBase58();
      window.confirmSolanaNetworkIntent = async () => true;
      window.tmOfframpPollIntervalMs = 20;
      window.tmOfframpPollLimitMs = 200;
      return { wallet: window.__cashoutWallet, b64: btoa(String.fromCharCode.apply(null, new Uint8Array(bytes))) };
    });

    await page.route("**/cdp/offramp/prepare_send", (route) =>
      route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ serialized_tx: fixture.b64, wallet_address: fixture.wallet })
      })
    );
    await page.route("**/cdp/offramp/cosign_send", (route) =>
      route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ ok: true, state: "pending", tx_signature: "Sig1", wallet_address: fixture.wallet })
      })
    );

    let answer = null;
    await page.route("**/cdp/offramp/send_status", (route) =>
      route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(answer) })
    );
    const run = () =>
      page.evaluate(async () => {
        try {
          await window.buildAndSendOfframpUsdcTransfer({ partnerUserRef: "tm-cashout-probe" });
          return null;
        } catch (e) {
          return String((e && e.message) || e);
        }
      });

    answer = { ok: true, state: "failed", message: "The transfer failed on Solana and no USDC was sent." };
    expect(await run()).toBe("The transfer failed on Solana and no USDC was sent.");

    answer = { ok: true, state: "expired", message: "The transfer expired before Solana confirmed it." };
    expect(await run()).toBe("The transfer expired before Solana confirmed it.");

    answer = { ok: true, state: "pending" };
    expect(await run()).toMatch(/still confirming on Solana\. Please do not send it again/);

    expect(refused).toEqual([]);
  });

  // THE RETRY, IN THE MODAL'S OWN CODE (turf-admin-pause-server-broadcast).
  // After a failed send the row stays `sending` (only #cosign rewinds it).
  // The modal's 5-second status poll used to follow `sending` to the
  // "settling" step, which hid the server's sentence and removed the button,
  // so "start the cash-out again" could not be done. And prepare_send refused
  // every `sending` row. This drives the modal's real component
  // (window.cdpRampFlow, phantomSend and _applyStatus) on a stand-in modal
  // store; the server half is test/controllers/cdp/offramp_sends_controller_test.rb.
  test("a failed send keeps its send step and its retry, and the retry goes through", async ({ page }) => {
    await page.addInitScript(() => {
      window.solana = {
        isPhantom: true,
        get publicKey() {
          return { toBase58: () => window.__cashoutWallet };
        },
        connect: async () => ({ publicKey: { toBase58: () => window.__cashoutWallet } }),
        signTransaction: async (tx) => tx
      };
    });
    const refused = await watchBrowserRpc(page);
    await page.goto("/");
    await expect.poll(() => page.evaluate(() => typeof window.buildAndSendOfframpUsdcTransfer)).toBe("function");
    expect(await page.evaluate(() => typeof window.cdpRampFlow)).toBe("function");

    const fixture = await page.evaluate(() => {
      const house = solanaWeb3.Keypair.generate();
      const wallet = solanaWeb3.Keypair.generate();
      const tx = new solanaWeb3.Transaction();
      tx.recentBlockhash = solanaWeb3.Keypair.generate().publicKey.toBase58();
      tx.feePayer = house.publicKey;
      tx.add(
        new solanaWeb3.TransactionInstruction({
          keys: [{ pubkey: wallet.publicKey, isSigner: true, isWritable: false }],
          programId: solanaWeb3.SystemProgram.programId,
          data: new Uint8Array([1, 2, 3])
        })
      );
      const bytes = tx.serialize({ requireAllSignatures: false, verifySignatures: false });
      window.__cashoutWallet = wallet.publicKey.toBase58();
      window.confirmSolanaNetworkIntent = async () => true;
      window.tmOfframpPollIntervalMs = 20;
      window.tmOfframpPollLimitMs = 2000;

      // The real component on a stand-in for the modal host's store.
      const props = { flow: "sell", step: "send", walletMode: "web3", partnerUserRef: "tm-cashout-probe" };
      const flow = window.cdpRampFlow();
      flow.$store = { modals: { current: () => ({ props }), advance: (patch) => Object.assign(props, patch) } };
      flow._startPoll = () => {};
      window.__flow = flow;
      window.__flowProps = props;
      return { wallet: window.__cashoutWallet, b64: btoa(String.fromCharCode.apply(null, new Uint8Array(bytes))) };
    });

    let prepares = 0;
    await page.route("**/cdp/offramp/prepare_send", (route) => {
      prepares += 1;
      return route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ serialized_tx: fixture.b64, wallet_address: fixture.wallet })
      });
    });
    await page.route("**/cdp/offramp/cosign_send", (route) =>
      route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ ok: true, state: "pending", tx_signature: "Sig1", wallet_address: fixture.wallet })
      })
    );
    let answer = { ok: true, state: "pending" };
    await page.route("**/cdp/offramp/send_status", (route) =>
      route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(answer) })
    );
    const poll = (status) => page.evaluate((s) => window.__flow._applyStatus({ status: s }), status);
    const step = () => page.evaluate(() => window.__flowProps.step);

    // 1. The send is in flight and the row reads `sending`. The step stays.
    await page.evaluate(() => {
      window.__sendDone = window.__flow.phantomSend();
    });
    await expect.poll(() => page.evaluate(() => window.__flow.sendStatus)).toMatch(/Waiting for Solana/);
    await poll("sending");
    expect(await step()).toBe("send");

    // 2. It fails. The server's sentence is on the send step, and the poll
    //    (the row is STILL `sending`) does not take the step away.
    answer = { ok: true, state: "failed", message: "The transfer failed on Solana and no USDC was sent. Please start the cash-out again." };
    await page.evaluate(() => window.__sendDone);
    expect(await page.evaluate(() => window.__flowProps.sendError)).toMatch(/start the cash-out again/);
    await poll("sending");
    expect(await step()).toBe("send");
    expect(await page.evaluate(() => window.__flow.sendBusy)).toBe(false);

    // 3. Starting again asks the server to prepare again, and goes through.
    answer = { ok: true, state: "confirmed", tx_signature: "Sig2" };
    await page.evaluate(() => window.__flow.phantomSend());
    expect(prepares).toBe(2);
    expect(await page.evaluate(() => window.__flowProps.sendError)).toBe("");
    expect(await step()).toBe("settling");

    // 4. CONTROL: a send this tab did NOT make is still followed.
    await page.evaluate(() => {
      window.__flowProps.step = "send";
    });
    await poll("sending");
    expect(await step()).toBe("settling");

    expect(refused).toEqual([]);
  });

  // AFTER A RELOAD (send-verdict-needs-confirmed). A `sending` row opens the
  // modal at "settling". When its send was dead, the step stayed there with
  // no message and no button until the cash-out window ended. The status poll
  // now asks /cdp/offramp/send_status from that step, and a `failed` or
  // `expired` answer returns to the send step with the server's sentence.
  // `pending` changes nothing: a send that can still land offers no retry.
  test("a reloaded cash-out whose send is dead leaves settling for the send step", async ({ page }) => {
    await page.goto("/");
    await expect.poll(() => page.evaluate(() => typeof window.cdpRampFlow)).toBe("function");

    await page.evaluate(() => {
      const props = { flow: "sell", step: "settling", walletMode: "web3", partnerUserRef: "tm-cashout-reload" };
      const flow = window.cdpRampFlow();
      flow.$store = { modals: { current: () => ({ props }), advance: (patch) => Object.assign(props, patch) } };
      flow._startPoll = () => {};
      window.__flow = flow;
      window.__flowProps = props;
    });

    let answer = { ok: true, state: "pending", message: "Waiting for Solana to confirm." };
    let asks = 0;
    await page.route("**/cdp/offramp/send_status", (route) => {
      asks += 1;
      return route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(answer) });
    });
    const poll = (status) => page.evaluate((s) => window.__flow._applyStatus({ status: s }), status);
    const step = () => page.evaluate(() => window.__flowProps.step);

    // 1. Still able to land: the server is asked, and nothing moves.
    await poll("sending");
    await expect.poll(() => asks).toBe(1);
    expect(await step()).toBe("settling");
    expect(await page.evaluate(() => window.__flowProps.sendError || "")).toBe("");

    // 2. The chain says it is dead: back to the send step, with the sentence.
    answer = { ok: true, state: "expired", message: "The transfer was not confirmed in time and no USDC was sent. Please start the cash-out again." };
    await poll("sending");
    await expect.poll(step).toBe("send");
    expect(await page.evaluate(() => window.__flowProps.sendError)).toMatch(/start the cash-out again/);

    // 3. And it stays there: the row still reads `sending`.
    await poll("sending");
    expect(await step()).toBe("send");

    // 4. CONTROL: a managed-wallet cash-out at settling asks nothing. The
    //    Phantom poll that follows is then the very next request the server
    //    sees, so the count rises by exactly one.
    const before = asks;
    answer = { ok: true, state: "pending" };
    await page.evaluate(() => {
      window.__flowProps.step = "settling";
      window.__flowProps.walletMode = "web2";
      window.__flowProps.sendError = "";
    });
    await poll("sending");
    expect(await step()).toBe("settling");
    await page.evaluate(() => {
      window.__flowProps.walletMode = "web3";
    });
    await poll("sending");
    await expect.poll(() => asks).toBe(before + 1);
    expect(await step()).toBe("settling");
  });
});

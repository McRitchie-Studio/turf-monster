// THE RENAME'S RETURN LEG, asserted on the REAL route a wallet comes back to.
//
// Sibling of contest_entry_callback_registration.spec.js, and written the same
// way for the same reason: a spec that asserts "the intent is registered" on a
// page that happens to render the rename modal proves nothing about the page the
// wallet actually returns to. walletOps.resume() consumes the journal at take()
// BEFORE requireHandler runs, so an intent missing HERE loses the rename after
// the user has already approved it in their wallet — on-chain, unmirrored, with
// nothing left to retry.
//
// WHAT ONLY A BROWSER CAN SAY. The unit tests drive the handlers extracted from
// the partial; they cannot see whether the layout put them on this route, nor
// whether they survive being parsed as part of a real document. This file visits
// the callback and asserts nothing about any other page.
const { test, expect } = require("@playwright/test");
const { watchBrowserRpc } = require("./no_browser_rpc.js");

const CALLBACK = "/auth/phantom/callback";

test.describe("the page a wallet returns a rename to", () => {
  test("registers username_rename on the callback route itself @smoke", async ({ page }) => {
    // No query params: the callback's own script bails early without a pending
    // journal, which is fine — registration happens at page load, before any of
    // that, and is exactly what must be present when a REAL return arrives.
    await page.goto(CALLBACK);

    await expect
      .poll(() => page.evaluate(() => typeof window.SolanaStudio?.walletOps?.defined))
      .toBe("function");

    const registered = await page.evaluate(() =>
      window.SolanaStudio.walletOps.defined("username_rename")
    );

    expect(
      registered,
      "an unregistered intent here loses a rename that is already on-chain"
    ).toBe(true);
  });

  test("every global the return leg reaches for is present on that page @smoke", async ({ page }) => {
    // `defined()` only proves a NAME was registered. complete() then reaches for
    // more things by name, and each one is a TypeError thrown after the user
    // approved — the single most expensive place to discover a missing global.
    // tmRenameFetch exists because its importmap-module original (authedFetch)
    // is NOT reliably here. The relay and status URLs are the server's half of
    // the send: without them the signed rename has nowhere to go. And there is
    // NO poll against an RPC endpoint any more: the old tmRenamePollConfirmation
    // is asserted absent, with the body attribute it read.
    await page.goto(CALLBACK);
    await expect
      .poll(() => page.evaluate(() => typeof window.tmCompleteUsernameRename))
      .toBe("function");

    const shapes = await page.evaluate(() => ({
      prepare: typeof window.tmPrepareUsernameRename,
      complete: typeof window.tmCompleteUsernameRename,
      fetch: typeof window.tmRenameFetch,
      post: typeof window.tmRenamePost,
      wait: typeof window.tmRenameAwaitConfirmation,
      finalizeUrl: window.tmUsernameRenameFinalizeUrl,
      relayUrl: window.tmUsernameRenameRelayUrl,
      statusUrl: window.tmUsernameRenameStatusUrl,
      browserPoll: typeof window.tmRenamePollConfirmation,
      rpcUrl: document.body.dataset.solanaRpcUrl ?? null,
    }));

    expect(shapes).toEqual({
      prepare: "function",
      complete: "function",
      fetch: "function",
      post: "function",
      wait: "function",
      finalizeUrl: "/account/confirm_username",
      relayUrl: "/account/relay_username",
      statusUrl: "/account/username_status",
      browserPoll: "undefined",
      rpcUrl: null,
    });
  });

  test("complete() finishes a wallet-broadcast rename on this page @smoke", async ({ page }) => {
    // THE RETURN LEG, END TO END, in a real browser on the real route — with the
    // wallet and the SERVER's answers stubbed and nothing else. This is the beat
    // that has no desktop equivalent: on the inline transport studio-engine's
    // leveling modal posts confirm_username itself, and here that modal does not
    // exist, so if complete() does not post it nobody does.
    //
    // AND IT MAKES NO SOLANA RPC CALL. This leg used to poll getSignatureStatuses
    // from the page, against an endpoint that on mainnet answers 403 to a
    // browser: the wallet had already put the rename on chain, the poll timed
    // out at sixty seconds, and the app never wrote the name. The spec answers
    // the way mainnet does and asserts nothing was asked.
    const refused = await watchBrowserRpc(page);
    await page.goto(CALLBACK);
    await expect
      .poll(() => page.evaluate(() => typeof window.tmCompleteUsernameRename))
      .toBe("function");

    const outcome = await page.evaluate(async () => {
      const posted = [];
      // THE CSRF TAG IS INSTALLED BY THIS TEST, and that is the point rather than
      // a shortcut. The e2e server disables forgery protection, so
      // csrf_meta_tags emits NOTHING on any page here — measured: absent on "/"
      // too, not just on this route. Asserting the token was non-empty as it
      // shipped would therefore have measured the environment and failed on
      // correct code, which is exactly what the first cut of this file did.
      // Installing the tag makes the LIVE-READ path observable in a browser
      // regardless of how that server is configured.
      const meta = document.createElement("meta");
      meta.name = "csrf-token";
      meta.content = "LIVE_CSRF";
      document.head.appendChild(meta);

      window.tmRenamePollIntervalMs = 20;
      window.authedFetch = undefined;
      const realFetch = window.fetch.bind(window);
      const json = (body) => Promise.resolve({ status: 200, ok: true, json: () => Promise.resolve(body) });
      let statusAsks = 0;
      window.fetch = (url, opts) => {
        const path = String(url);
        const record = () => posted.push({ url: path, body: JSON.parse(opts.body), csrf: opts.headers["X-CSRF-Token"] });
        if (path.includes("relay_username")) {
          record();
          return json({ status: "ok", state: "pending", signature: "WALLET_SIG" });
        }
        if (path.includes("username_status")) {
          record();
          statusAsks += 1;
          return json({ status: "ok", state: statusAsks % 2 ? "pending" : "confirmed", signature: "WALLET_SIG" });
        }
        if (path.includes("confirm_username")) {
          record();
          return json({ status: "saved", username: "zed" });
        }
        return realFetch(url, opts);
      };

      const ctx = {
        token: "TOK",
        finalizeUrl: window.tmUsernameRenameFinalizeUrl,
        csrfToken: "JOURNALLED_CSRF",
      };
      const result = { sendStrategy: "wallet-broadcasts", signature: "WALLET_SIG", signedTransaction: null };

      const value = await window.tmCompleteUsernameRename(ctx, result, { transaction: "unused" });

      // SECOND PASS, WITH THE TAG GONE — a document served without
      // csrf_meta_tags, which is what sent the first cut of this file red.
      meta.remove();
      await window.tmCompleteUsernameRename(ctx, result, { transaction: "unused" });

      return { value, posted };
    });

    expect(refused, "the rename's return leg made a Solana RPC request from the browser").toEqual([]);

    const first = outcome.posted.slice(0, 4);
    expect(first.map((post) => new URL(post.url, "http://x").pathname)).toEqual([
      "/account/relay_username",
      "/account/username_status",
      "/account/username_status",
      "/account/confirm_username",
    ]);
    // The wallet sent it, so the server is told the signature and sends nothing.
    expect(first[0].body).toEqual({ token: "TOK", signature: "WALLET_SIG" });
    expect(first[1].body).toEqual({ token: "TOK" });
    expect(first[3].body).toEqual({ token: "TOK", proof: "WALLET_SIG" });
    // This document's OWN tag wins while it has one — it cannot be stale.
    expect(first.map((post) => post.csrf)).toEqual(["LIVE_CSRF", "LIVE_CSRF", "LIVE_CSRF", "LIVE_CSRF"]);
    // And with no tag at all the caller's journalled token carries it, rather
    // than an empty header 422-ing a rename that is already on-chain.
    const second = outcome.posted.slice(4);
    expect(second.length).toBeGreaterThan(0);
    expect(
      second.every((post) => post.csrf === "JOURNALLED_CSRF"),
      "the ctx fallback must cover a document with no csrf tag"
    ).toBe(true);
    // studio-engine's callback navigates to result.value.redirect, falling back
    // to '/'. Without this the user lands on the site root after a rename.
    expect(outcome.value.redirect).toBe("/account");
    expect(outcome.value.proof).toBe("WALLET_SIG");
  });

  test("complete() hands a wallet-signed rename to the server to broadcast @smoke", async ({ page }) => {
    // THE OTHER SEND STRATEGY: every desktop rename and every Phantom mobile
    // rename. The page holds signed bytes and used to send them itself, through
    // `new solanaWeb3.Connection(<the body's RPC URL>).sendRawTransaction`. On
    // mainnet that call was refused and the rename never left the browser. The
    // bytes now go to the app's own relay endpoint, exactly as the wallet
    // returned them, and the page asks the server what became of them.
    const refused = await watchBrowserRpc(page);
    await page.goto(CALLBACK);
    await expect
      .poll(() => page.evaluate(() => typeof window.tmCompleteUsernameRename))
      .toBe("function");

    const posted = [];
    await page.route("**/account/relay_username", async (route) => {
      posted.push({ path: "relay", body: route.request().postDataJSON() });
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ status: "ok", state: "pending", signature: "BUILT_SIG" }),
      });
    });
    await page.route("**/account/username_status", async (route) => {
      posted.push({ path: "status", body: route.request().postDataJSON() });
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ status: "ok", state: "confirmed", signature: "BUILT_SIG" }),
      });
    });
    await page.route("**/account/confirm_username", async (route) => {
      posted.push({ path: "finalize", body: route.request().postDataJSON() });
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ status: "saved", username: "zed" }),
      });
    });

    const outcome = await page.evaluate(async () => {
      window.tmRenamePollIntervalMs = 20;
      const ctx = { token: "TOK", finalizeUrl: window.tmUsernameRenameFinalizeUrl, csrfToken: "CSRF" };
      const result = { sendStrategy: "app-broadcasts", signature: null, signedTransaction: "SIGNEDBASE58WIRE" };
      try {
        return { value: await window.tmCompleteUsernameRename(ctx, result, { transaction: "unused" }) };
      } catch (e) {
        return { error: String((e && e.message) || e) };
      }
    });

    expect(refused, "the rename page reached for a Solana RPC endpoint").toEqual([]);
    expect(outcome.error).toBeUndefined();
    expect(posted).toEqual([
      { path: "relay", body: { token: "TOK", signed_tx: "SIGNEDBASE58WIRE", encoding: "base58" } },
      { path: "status", body: { token: "TOK" } },
      { path: "finalize", body: { token: "TOK", proof: "BUILT_SIG" } },
    ]);
    expect(outcome.value).toEqual({ proof: "BUILT_SIG", redirect: "/account" });
  });

  test("the callback page does NOT render the account page @smoke", async ({ page }) => {
    // THE CONTROL. Without it, everything above would still pass if someone
    // "fixed" a missing registration by rendering account chrome onto the
    // callback route — which would work, and would drag a signed-in page onto a
    // route that must serve a signed-out wallet return. If this goes red, the
    // registration moved back somewhere page-specific.
    await page.goto(CALLBACK);

    const hasRenameModal = await page.evaluate(
      () => !!document.querySelector('[x-data^="levelingActionModal"]')
    );
    expect(hasRenameModal, "the intent must be registered independently of the rename UI").toBe(false);
  });
});

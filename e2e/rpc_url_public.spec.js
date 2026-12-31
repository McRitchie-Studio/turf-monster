const { test, expect } = require("@playwright/test");
const { watchBrowserRpc } = require("./no_browser_rpc.js");

// THE BROWSER HOLDS NO SOLANA RPC ENDPOINT.
//
// This file used to assert the opposite: that `data-solana-rpc-url` was on the
// body and that web3.js could build a Connection from it (the browser half of
// redact-helius-key-from-browser). That value was credential-free, and on
// mainnet it was useless: with SOLANA_PUBLIC_RPC_URL unset it resolved to the
// public cluster endpoint, which answers 403 to any request carrying an Origin
// header. Every flow that built a Connection on it failed for real users while
// this spec, which only CONSTRUCTED the Connection and never sent through it,
// stayed green.
//
// The server relays and confirms now (turf-wallet-flows-server-broadcast), so
// the invariant tightens: an endpoint that is never handed over cannot be
// credentialed and cannot be the wrong one. The Ruby tier
// (test/integration/no_browser_rpc_guard_test.rb) reads the source and the
// rendered bytes. Only a browser can say what the page's scripts actually DO
// once they run, which is this file.
test.describe("browser-facing Solana RPC endpoint", () => {
  test("a loaded page holds no RPC endpoint and makes no RPC request", async ({ page }) => {
    const refused = await watchBrowserRpc(page);

    for (const path of ["/contests", "/proof-of-reserves", "/auth/phantom/callback"]) {
      await page.goto(path);
      // Let the page's own boot work run: the navbar hydrate, the wallet
      // watcher, the callback's journal check.
      await page.waitForLoadState("networkidle");

      const held = await page.evaluate(() => ({
        attribute: document.body.dataset.solanaRpcUrl ?? null,
        anyRpcAttribute: !!document.querySelector("[data-rpc-url], [data-solana-rpc-url]"),
        poll: typeof window.pollConfirmation,
        markup: /api\.(mainnet-beta|devnet|testnet)\.solana\.com/.test(document.body.outerHTML),
      }));

      expect(held, `${path} hands the browser an RPC endpoint`).toEqual({
        attribute: null,
        anyRpcAttribute: false,
        poll: "undefined",
        markup: false,
      });
    }

    expect(refused, "a page made a Solana RPC request from the browser").toEqual([]);
  });
});

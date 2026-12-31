const { test, expect } = require("@playwright/test");
const path = require("path");
const { loginAdmin, reseed } = require("./helpers");
const { watchBrowserRpc } = require("./no_browser_rpc");

// THE BRAKE IS SENT BY THE SERVER (turf-admin-pause-server-broadcast).
//
// /admin/vault_state (pause, unpause) and /admin/vault_init used to build a
// web3.js Connection and send the signed transaction from the operator's
// browser. On mainnet the only endpoint a page may be handed is the public
// cluster one, and it answers 403 to any request with a browser Origin. So the
// EMERGENCY PAUSE was signed in Phantom and then never sent.
//
// What only a browser can prove, and what this file holds:
//
//   1. On all three actions the page makes ZERO Solana RPC calls. Every
//      JSON-RPC request the browser attempts is answered 403 here, as mainnet
//      answers it, and recorded. A page that still sent from the browser would
//      both fail its action and leave a record.
//   2. The wire the SERVER sent carries the signature the operator's wallet
//      made in this browser, in the slot the server reserved for it.
//   3. Every state the server can report reaches the operator's eyes: exactly
//      one badge, the message, the signature, the chain's error. Never a
//      status line that stops moving.
//
// WHAT IS REAL AND WHAT IS STAGED. Real: the pages, the Stimulus controller on
// the buttons, cosign_signatures.js, operator_relay.js, and on the server the
// build, relay, relay_status and confirm actions with Solana::OperatorRelay
// and Solana::SignedRelay. Staged: the chain (TestController
// #stage_operator_chain), because the e2e stack's RPC is a dead loopback, and
// the operator's Phantom (the lab below). No real key and no real cluster: the
// server signs with the test-env key and the lab with keys from fixed seeds.
//
// The server halves, refusal by refusal, are in
// test/services/solana/operator_relay_test.rb and
// test/controllers/admin/operator_relay_endpoints_test.rb.

// Screenshots of each panel state, when a directory is named. Not an
// assertion: the lane runs without it.
const SHOTS = process.env.OPERATOR_RELAY_SHOTS || null;
async function shot(page, name, { panelShown = true } = {}) {
  if (!SHOTS) return;
  if (panelShown) await page.locator("#operator-relay-panel").scrollIntoViewIfNeeded();
  await page.screenshot({ path: path.join(SHOTS, name + ".png"), fullPage: false });
}

// The operator's Phantom: two accounts from fixed seeds, one active at a time.
// NOTHING ADVANCES THE ACCOUNT BUT switchAccount(), so a flow that needs the
// second wallet has to ask for it (same reasoning as
// e2e/cosign_two_wallet_signatures.spec.js).
const SEEDS = [41, 42];

async function installPhantomLab(page) {
  await page.addInitScript((seeds) => {
    const lab = (window.__vaultLab = {
      active: 0,
      signed: [],
      keypairs: null,
      load() {
        if (!lab.keypairs && window.solanaWeb3) {
          lab.keypairs = seeds.map((n) => window.solanaWeb3.Keypair.fromSeed(new Uint8Array(32).fill(n)));
        }
        return lab.keypairs;
      },
      address(index) {
        const keys = lab.load();
        return keys ? keys[index].publicKey.toBase58() : null;
      },
      switchAccount() {
        lab.active = Math.min(lab.active + 1, seeds.length - 1);
      }
    });

    window.solana = {
      isPhantom: true,
      get publicKey() {
        const key = lab.address(lab.active);
        return key ? { toBase58: () => key } : null;
      },
      connect: async () => ({ publicKey: window.solana.publicKey }),
      signTransaction: async (tx) => {
        lab.signed.push(lab.address(lab.active));
        tx.partialSign(lab.load()[lab.active]);
        return tx;
      }
    };

    // What the ENFORCED policy blocked on this page (the report-only strict
    // policy also raises this event, with disposition "report").
    window.__cspBlocked = [];
    document.addEventListener("securitypolicyviolation", (event) => {
      if (event.disposition === "enforce") {
        window.__cspBlocked.push({ directive: event.effectiveDirective, blocked: event.blockedURI });
      }
    });

    // Read the chain every 150 ms, and call a transaction overdue after 1.2 s,
    // so the spec does not wait out the operator's real intervals.
    window.tmOperatorRelayPollIntervalMs = 150;
    window.tmOperatorRelayOverdueMs = 1200;
  }, SEEDS);
}

// The lab's addresses, read from a page that has web3.js. They are needed
// BEFORE the vault page renders: the staged VaultState seats them. The page
// is read on a staged chain too, because the stack's own RPC is a dead
// loopback and the page reads the vault to render.
async function walletAddresses(page, request) {
  await stage(request, [], "active", "silent");
  await page.goto("/admin/vault_init");
  await page.waitForFunction(() => !!window.solanaWeb3);
  return page.evaluate(() => [window.__vaultLab.address(0), window.__vaultLab.address(1)]);
}

async function stage(request, wallets, vault, chain) {
  const form = { vault, chain, wallets: wallets.join(",") };
  const response = await request.post("/test/stage_operator_chain", { form });
  expect(response.ok()).toBe(true);
  return response.json();
}

async function retune(request, chain) {
  const response = await request.post("/test/retune_operator_chain", { form: { chain } });
  expect(response.ok()).toBe(true);
}

async function chainCalls(request) {
  return (await request.get("/test/operator_chain_calls")).json();
}

// Every answer the relay and status endpoints gave, read off the wire. Kept
// in Node so it survives the page's reload after a confirmed action.
function recordAnswers(page) {
  const answers = [];
  page.on("response", async (response) => {
    if (!/\/admin\/vault_(state|init)\/relay(_status)?$/.test(new URL(response.url()).pathname)) return;
    try {
      answers.push({ status: response.status(), ...(await response.json()) });
    } catch (_) {}
  });
  return answers;
}

// The network-guard modal is never clicked here, and the pause's own
// confirm() names the network: accept both.
async function readyToSign(page) {
  page.on("dialog", (dialog) => dialog.accept());
  await page.waitForFunction(() => !!(window.operatorRelay && window.cosignSignatures && window.solanaWeb3));
  await page.evaluate(() => {
    window.confirmSolanaNetworkIntent = async () => true;
  });
}

async function openVaultState(page, wallets) {
  await page.goto("/admin/vault_state");
  await readyToSign(page);
  await page.locator('select[name="cosigner_pubkey"]').selectOption(wallets[0]);
}

async function startPause(page, wallets) {
  await openVaultState(page, wallets);
  await page.locator('input[name="reason"]').fill("e2e drill");
  await page.locator("#vault-pause-btn").click();
}

const panel = (page) => page.locator("#operator-relay-panel");

// Exactly one badge shows, and it is the state's. `hidden` has to beat the
// badge's own `inline-flex`, which only a browser can say.
async function expectState(page, state) {
  await expect(panel(page)).toHaveAttribute("data-relay-state", state, { timeout: 15_000 });
  await expect(panel(page)).toBeVisible();
  const visible = await panel(page)
    .locator("[data-relay-badge]")
    .evaluateAll((badges) => badges.filter((b) => b.offsetParent !== null).map((b) => b.dataset.relayBadge));
  expect(visible).toEqual([state]);
}

// The wire the SERVER sent, decoded with the page's own web3.js.
async function decodeSent(page, wire) {
  return page.evaluate((b64) => {
    const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
    const tx = window.solanaWeb3.Transaction.from(bytes);
    return {
      verifies: tx.verifySignatures(),
      signers: tx.signatures.filter((pair) => pair.signature).map((pair) => pair.publicKey.toBase58()),
      programs: tx.instructions.map((ix) => ix.programId.toBase58())
    };
  }, wire);
}

test.beforeEach(async ({ request }) => await reseed(request));
// The staged chain is process-wide and the lane runs one server.
test.afterEach(async ({ request }) => {
  await request.post("/test/stage_operator_chain", { form: { chain: "off" } });
});

test.describe("The operator's vault actions are sent by the server", () => {
  test("pause: Phantom signs, the server sends, the browser makes no RPC call @smoke", async ({ page, request }) => {
    await installPhantomLab(page);
    await loginAdmin(page);
    const refused = await watchBrowserRpc(page);
    const answers = recordAnswers(page);
    const wallets = await walletAddresses(page, request);
    const staged = await stage(request, wallets, "active", "silent");

    // Hidden until there is something to say.
    await openVaultState(page, wallets);
    await expect(panel(page)).toBeHidden();
    await expect(page.locator("#cosign-config")).toHaveCount(0);
    await shot(page, "01-vault-state-before-pause", { panelShown: false });

    await page.locator('input[name="reason"]').fill("e2e drill");
    await page.locator("#vault-pause-btn").click();

    // 1. SENT, UNCONFIRMED: the node took it, the chain has not confirmed.
    await expectState(page, "sent_unconfirmed");
    await expect(panel(page).locator("[data-relay-message]")).toContainText("SENT, UNCONFIRMED");
    await expect(panel(page).locator("[data-relay-signature]")).not.toBeEmpty();
    await expect(page.locator("#vault-pause-btn")).toBeDisabled();
    await shot(page, "02-pause-sent-unconfirmed");

    // The whole flow so far ran under the page's ENFORCED connect-src, and
    // nothing of the app's was blocked. Then the control: this page cannot
    // reach an RPC provider even if code asked it to. The browser refuses
    // before a request exists, so the 403 route above never sees it.
    expect(await page.evaluate(() => window.__cspBlocked)).toEqual([]);
    const reached = await page.evaluate(async () => {
      try {
        await fetch("https://api.mainnet-beta.solana.com", { method: "POST", body: "{}" });
        return "answered";
      } catch (_) {
        return "blocked";
      }
    });
    expect(reached).toBe("blocked");
    const blocked = await page.evaluate(() => window.__cspBlocked);
    expect(blocked).toHaveLength(1);
    expect(blocked[0].directive).toBe("connect-src");
    expect(blocked[0].blocked).toMatch(/^https:\/\/api\.mainnet-beta\.solana\.com\/?$/);
    expect(refused).toEqual([]);

    // 2. CONFIRMED, then the server verifies and the page reloads.
    const confirmed = page.waitForResponse((r) => new URL(r.url()).pathname === "/admin/vault_state/confirm");
    await retune(request, "confirmed");
    expect((await confirmed).status()).toBe(200);
    await expect.poll(() => answers.map((a) => a.state)).toContain("confirmed");

    // 3. THE SERVER SENT ONE WIRE, signed by its own key and this wallet:
    //    one instruction of the app's program behind the builder's two
    //    ComputeBudget instructions, and nothing else.
    const calls = await chainCalls(request);
    expect(calls.sent).toHaveLength(1);
    expect(calls.simulated).toBe(1);
    await page.waitForFunction(() => !!window.solanaWeb3);
    const sent = await decodeSent(page, calls.sent[0]);
    expect(sent.verifies).toBe(true);
    expect(sent.signers.sort()).toEqual([staged.admin, wallets[0]].sort());
    const COMPUTE_BUDGET = "ComputeBudget111111111111111111111111111111";
    expect(sent.programs.filter((program) => program !== COMPUTE_BUDGET)).toHaveLength(1);
    expect(sent.programs.filter((program) => program === COMPUTE_BUDGET)).toHaveLength(2);

    // 4. No answer handed the browser an endpoint, and the browser asked none.
    expect(JSON.stringify(answers)).not.toMatch(/https?:\/\//);
    expect(refused).toEqual([]);
  });

  test("unpause: two wallets sign in turn, the server sends, the browser makes no RPC call", async ({ page, request }) => {
    await installPhantomLab(page);
    await loginAdmin(page);
    const refused = await watchBrowserRpc(page);
    const answers = recordAnswers(page);
    const wallets = await walletAddresses(page, request);
    const staged = await stage(request, wallets, "paused", "silent");

    await openVaultState(page, wallets);
    await page.locator('select[name="extra_cosigner"]').selectOption(wallets[1]);
    await page.locator("#vault-unpause-btn").click();

    // Unpause needs three signatures: the flow stops and asks for the second
    // wallet, and only this test answers.
    await expect(page.locator("#vault-action-status")).toContainText("Switch Phantom", { timeout: 15_000 });
    await page.evaluate(() => window.__vaultLab.switchAccount());

    await expectState(page, "sent_unconfirmed");
    await shot(page, "08-unpause-sent-unconfirmed");
    expect(await page.evaluate(() => window.__vaultLab.signed)).toEqual(wallets);

    const confirmed = page.waitForResponse((r) => new URL(r.url()).pathname === "/admin/vault_state/confirm");
    await retune(request, "confirmed");
    expect((await confirmed).status()).toBe(200);
    await expect.poll(() => answers.map((a) => a.state)).toContain("confirmed");

    const calls = await chainCalls(request);
    expect(calls.sent).toHaveLength(1);
    await page.waitForFunction(() => !!window.solanaWeb3);
    const sent = await decodeSent(page, calls.sent[0]);
    expect(sent.verifies).toBe(true);
    expect(sent.signers.sort()).toEqual([staged.admin, ...wallets].sort());
    expect(refused).toEqual([]);
  });

  test("vault init: Phantom signs, the server sends, the browser makes no RPC call", async ({ page, request }) => {
    await installPhantomLab(page);
    await loginAdmin(page);
    const refused = await watchBrowserRpc(page);
    const answers = recordAnswers(page);
    const wallets = await walletAddresses(page, request);
    const staged = await stage(request, wallets, "uninitialized", "silent");

    await page.goto("/admin/vault_init");
    await readyToSign(page);
    await expect(panel(page)).toBeHidden();
    await expect(page.locator("#cosign-config")).toHaveCount(0);
    await page.locator('input[name="creator_pubkey"]').fill(wallets[0]);
    await page.locator('input[name="signer_1"]').fill(wallets[0]);
    await page.locator('input[name="signer_2"]').fill(wallets[1]);
    await page.locator('input[name="signer_3"]').fill(staged.admin);
    await page.locator("#vault-init-btn").click();

    await expectState(page, "sent_unconfirmed");
    await shot(page, "09-vault-init-sent-unconfirmed");

    const confirmed = page.waitForResponse((r) => new URL(r.url()).pathname === "/admin/vault_init/confirm");
    await retune(request, "confirmed");
    expect((await confirmed).status()).toBe(200);
    await expect.poll(() => answers.map((a) => a.state)).toContain("confirmed");

    const calls = await chainCalls(request);
    expect(calls.sent).toHaveLength(1);
    await page.waitForFunction(() => !!window.solanaWeb3);
    const sent = await decodeSent(page, calls.sent[0]);
    expect(sent.verifies).toBe(true);
    expect(sent.signers.sort()).toEqual([staged.admin, wallets[0]].sort());
    expect(refused).toEqual([]);
  });
});

test.describe("The pause fails loudly", () => {
  test("NOT SENT: the program refuses in simulation, and the page names the error", async ({ page, request }) => {
    await installPhantomLab(page);
    await loginAdmin(page);
    const refused = await watchBrowserRpc(page);
    const wallets = await walletAddresses(page, request);
    await stage(request, wallets, "active", "refuse");

    await startPause(page, wallets);

    await expectState(page, "not_sent");
    await expect(panel(page).locator("[data-relay-message]")).toContainText("NOT SENT");
    await expect(panel(page).locator("[data-relay-error]")).toContainText("InsufficientSigners");
    await expect(panel(page).locator("[data-relay-next]")).toContainText("Nothing left the server");
    await expect(page.locator("#vault-pause-btn")).toBeEnabled();
    await shot(page, "03-pause-not-sent-program-refused");

    expect((await chainCalls(request)).sent).toHaveLength(0);
    expect(refused).toEqual([]);
  });

  test("FAILED ON CHAIN: the page shows the chain's own error and releases the button", async ({ page, request }) => {
    await installPhantomLab(page);
    await loginAdmin(page);
    const refused = await watchBrowserRpc(page);
    const wallets = await walletAddresses(page, request);
    await stage(request, wallets, "active", "silent");

    await startPause(page, wallets);
    await expectState(page, "sent_unconfirmed");
    await retune(request, "failed");

    await expectState(page, "failed");
    await expect(panel(page).locator("[data-relay-message]")).toContainText("FAILED on chain");
    await expect(panel(page).locator("[data-relay-error]")).toContainText("6046");
    await expect(panel(page).locator("[data-relay-error]")).toContainText("InsufficientSigners");
    await expect(panel(page).locator("[data-relay-signature]")).not.toBeEmpty();
    await expect(page.locator("#vault-pause-btn")).toBeEnabled();
    await shot(page, "04-pause-failed-on-chain");
    expect(refused).toEqual([]);
  });

  test("SEND UNCLEAR and STATUS UNREAD: an RPC failure is shown as what it is, and never as an outcome", async ({ page, request }) => {
    await installPhantomLab(page);
    await loginAdmin(page);
    const refused = await watchBrowserRpc(page);
    const answers = recordAnswers(page);
    const wallets = await walletAddresses(page, request);
    await stage(request, wallets, "active", "send_down");
    // The send times out AND the status read fails: the worst the provider
    // can do to the brake.
    await retune(request, "unread");

    await startPause(page, wallets);

    await expect.poll(() => answers.map((a) => a.state), { timeout: 15_000 }).toContain("send_unclear");
    await expectState(page, "status_unread");
    await expect(panel(page).locator("[data-relay-message]")).toContainText("STATUS UNREAD");
    await expect(panel(page).locator("[data-relay-signature]")).not.toBeEmpty();
    await shot(page, "05-pause-status-unread");

    // The provider recovers; the chain has nothing yet. Still not an outcome.
    await retune(request, "silent");
    await expectState(page, "sent_unconfirmed");

    // OVERDUE: said in words, with the signature, and the button comes back.
    await expect(panel(page).locator("[data-relay-next]")).toContainText("Still not confirmed after", { timeout: 15_000 });
    await expect(page.locator("#vault-pause-btn")).toBeEnabled();
    await expect(page.locator("#vault-action-status")).not.toBeEmpty();
    await shot(page, "06-pause-overdue-unconfirmed");

    // It lands after all, and the page says so without being asked again.
    const confirmed = page.waitForResponse((r) => new URL(r.url()).pathname === "/admin/vault_state/confirm");
    await retune(request, "confirmed");
    expect((await confirmed).status()).toBe(200);
    expect(refused).toEqual([]);
  });

  // THE BRAKE'S TIME BUDGET (turf-brake-hardening-and-drill). The provider
  // takes every request and never answers. Each RPC call used to run about 95
  // seconds, three in a row, before the page heard anything. The relay now
  // answers inside twelve seconds (Solana::OperatorRelay::TOTAL_BUDGET), says
  // SEND UNCLEAR, names the checks it skipped, and the page goes on reading.
  test("SEND UNCLEAR inside the budget: a provider that never answers does not hold the brake", async ({ page, request }) => {
    test.setTimeout(90_000);
    await installPhantomLab(page);
    await loginAdmin(page);
    const refused = await watchBrowserRpc(page);
    const answers = recordAnswers(page);
    const wallets = await walletAddresses(page, request);
    await stage(request, wallets, "active", "hang");

    const isRelay = (r) => new URL(r.url()).pathname === "/admin/vault_state/relay";
    const posted = page.waitForRequest(isRelay);
    const relayed = page.waitForResponse(isRelay, { timeout: 40_000 });
    await startPause(page, wallets);
    await posted;
    const postedAt = Date.now();
    const response = await relayed;
    const took = Date.now() - postedAt;

    expect(response.status()).toBe(200);
    const answer = await response.json();
    expect(answer.state).toBe("send_unclear");
    expect(answer.message).toContain("did not answer the send within 8 seconds");
    expect(answer.message).toContain("the status read and the simulation were skipped");
    expect(answer.tx_signature).toBeTruthy();
    // Twelve seconds of budget, and what the browser and the test server add.
    expect(took).toBeGreaterThan(11_000);
    expect(took).toBeLessThan(16_000);

    await expectState(page, "send_unclear");
    await expect(panel(page).locator("[data-relay-message]")).toContainText("did not answer the send within 8 seconds");
    await expect(panel(page).locator("[data-relay-signature]")).toHaveText(answer.tx_signature);
    await shot(page, "10-pause-send-unclear-provider-hung");

    // The wire left the server exactly once, and the status read that hangs
    // too is cut off and shown as what it is.
    expect((await chainCalls(request)).sent).toHaveLength(1);
    await expectState(page, "status_unread");
    await shot(page, "11-pause-status-unread-provider-hung");

    // The provider recovers and the pause is on chain: the page says so.
    const confirmed = page.waitForResponse((r) => new URL(r.url()).pathname === "/admin/vault_state/confirm", { timeout: 30_000 });
    await retune(request, "confirmed");
    expect((await confirmed).status()).toBe(200);
    expect(answers.map((a) => a.state)).toContain("confirmed");
    expect(refused).toEqual([]);
  });

  test("a signed-out operator is told nothing was confirmed, not left waiting", async ({ page, request }) => {
    await installPhantomLab(page);
    await loginAdmin(page);
    const refused = await watchBrowserRpc(page);
    const wallets = await walletAddresses(page, request);
    await stage(request, wallets, "active", "silent");

    await openVaultState(page, wallets);
    await page.locator('input[name="reason"]').fill("e2e drill");
    // The session ends between the build and the send. The app's answer to a
    // signed-out request reaches the page as it is, redirect and all.
    await page.route(/\/admin\/vault_state\/relay(_status)?$/, async (route) => {
      await page.context().clearCookies();
      const headers = { ...route.request().headers() };
      delete headers.cookie;
      const response = await route.fetch({ headers, maxRedirects: 0 });
      await route.fulfill({ response });
    });
    await page.locator("#vault-pause-btn").click();

    await expect(panel(page)).toBeVisible({ timeout: 15_000 });
    await expect(panel(page).locator("[data-relay-message]")).toContainText("no transaction state");
    const state = await panel(page).getAttribute("data-relay-state");
    expect(["send_unclear", "status_unread"]).toContain(state);
    await shot(page, "07-pause-signed-out-send-unclear");

    expect((await chainCalls(request)).sent).toHaveLength(0);
    expect(refused).toEqual([]);
  });
});

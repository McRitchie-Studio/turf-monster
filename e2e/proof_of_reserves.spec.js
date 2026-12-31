const { test, expect } = require("@playwright/test");
const { reseed } = require("./helpers");

// [system] /proof-of-reserves, as a signed-out visitor sees it.
//
// THE DEFECT THIS HOLDS. The page used to read the chain from the browser:
// one JSON-RPC call per account to the cluster's public endpoint, which
// answers 403 to any request carrying an Origin header. Every call failed and
// no visitor saw a balance. The SERVER reads now (Solana::ReserveReader), so
// the two things a browser can prove are:
//
//   1. the figures are on the page with NO browser request to any RPC host,
//      and no request that failed at all;
//   2. when the server's read fails, the page says "Balance unavailable" with
//      the time of the last good read, and shows no zero.
//
// POST /test/stage_reserves runs the real reader against a staged chain, so
// the page decodes, caches and renders by its production path.

const row = (page) => page.locator('[data-test="reserves-row"]', { hasText: "E2E Rail Contest" });
const banner = (page) => page.locator('[data-test="reserves-banner"]');

// Every request the page makes, sorted into what must never happen.
function watchNetwork(page, baseURL) {
  const seen = { rpc: [], failed: [], offOrigin: [], total: 0 };
  const origin = new URL(baseURL).origin;
  page.on("request", (request) => {
    seen.total += 1;
    const url = new URL(request.url());
    const body = request.method() === "POST" ? request.postData() || "" : "";
    const rpcHost = /solana\.com$|helius|quiknode|alchemy|rpc/i.test(url.hostname);
    if (rpcHost || body.includes('"jsonrpc"')) seen.rpc.push(`${request.method()} ${url.origin}${url.pathname}`);
    if (url.origin !== origin && !/^(data|blob):$/.test(url.protocol)) seen.offOrigin.push(url.origin);
  });
  page.on("requestfailed", (request) => seen.failed.push(`${request.url()} ${request.failure()?.errorText}`));
  page.on("response", (response) => {
    if (response.status() >= 400) seen.failed.push(`${response.status()} ${response.url()}`);
  });
  return seen;
}

async function stage(page, chain) {
  const res = await page.request.post("/test/stage_reserves", { data: { chain } });
  expect(res.ok()).toBe(true);
  return res.json();
}

test.beforeEach(async ({ page }) => {
  await reseed(page.request);
  const res = await page.request.post("/test/seed_contests", { data: { count: 1, onchain: true } });
  expect(res.ok()).toBe(true);
});

// The staged read installs a live cache store; reseed restores the lane's.
test.afterEach(async ({ page }) => {
  await page.request.post("/test/clear_seeded_contests");
  await reseed(page.request);
});

test("balances render from the server's read, with no browser RPC call and no failed request", async ({ page, baseURL }) => {
  const staged = await stage(page, "funded");
  expect(staged.status).toBe("ok");
  expect(staged.provider_calls, "every contest rides one batched provider call").toBe(1);

  const seen = watchNetwork(page, baseURL);
  await page.goto("/proof-of-reserves");
  await page.waitForLoadState("networkidle");

  await expect(page.locator('[data-test="proof-of-reserves"]')).toHaveAttribute("data-reserves-status", "ok");
  await expect(banner(page).locator('[data-field="solvency"]')).toHaveText("Solvent");
  await expect(banner(page).locator('[data-field="solvency"]')).toHaveClass(/text-mint/);
  await expect(banner(page).locator('[data-field="readAt"]')).toContainText(/Read from chain .* UTC/);

  const contests = await page.locator('[data-test="reserves-row"]').count();
  expect(staged.contests).toBe(contests);
  const total = `$${(150 * contests).toLocaleString("en-US", { minimumFractionDigits: 2 })}`;
  await expect(banner(page).locator('[data-field="reserves"]')).toHaveText(total);
  await expect(banner(page).locator('[data-field="obligations"]')).toHaveText(total);

  await expect(row(page)).toHaveAttribute("data-state", "ok");
  await expect(row(page).locator('[data-field="status"]')).toHaveText("Open");
  await expect(row(page).locator('[data-field="seasonId"]')).toHaveText("7");
  await expect(row(page).locator('[data-field="prizePool"]')).toHaveText("$150.00");
  await expect(row(page).locator('[data-field="poolNote"]')).toHaveText("Funds the guaranteed prize");
  await expect(row(page).locator('[data-field="prizes"]')).toHaveText("$150.00");
  await expect(row(page).locator('[data-field="currentEntries"]')).toHaveText("12");
  await expect(row(page).locator('[data-field="maxEntries"]')).toHaveText("30");
  await expect(row(page).locator('[data-field="entryFee"]')).toHaveText("$19.00");
  await expect(row(page).locator('[data-field="payoutList"]')).toHaveText(/1st\s*\$100\.00\s*2nd\s*\$50\.00/);
  await expect(page.locator('[data-test="reserves-row"][data-state="ok"]')).toHaveCount(contests);

  // CONTROL: the watcher saw this page load, so an empty list below is a measurement.
  expect(seen.total).toBeGreaterThan(1);
  expect(seen.rpc, "the browser called a Solana RPC").toEqual([]);
  expect(seen.failed, "a request failed").toEqual([]);

  // The page names no endpoint of its own, and holds no controller to call one.
  const own = await page.locator('[data-test="proof-of-reserves"]').evaluate((root) => root.outerHTML);
  expect(own).not.toMatch(/rpc-url|api\.(mainnet-beta|devnet|testnet)\.solana\.com|data-studio-controller/);
});

test("Refresh reloads the page, still with no browser RPC call", async ({ page, baseURL }) => {
  await stage(page, "funded");
  await page.goto("/proof-of-reserves");
  await expect(banner(page).locator('[data-field="solvency"]')).toHaveText("Solvent");

  const seen = watchNetwork(page, baseURL);
  const reloaded = page.waitForResponse((response) => new URL(response.url()).pathname === "/proof-of-reserves");
  await page.locator('[data-test="reserves-refresh"]').click();
  expect((await reloaded).status()).toBe(200);
  await expect(row(page).locator('[data-field="prizePool"]')).toHaveText("$150.00");
  await page.waitForLoadState("networkidle");
  expect(seen.rpc, "the browser called a Solana RPC").toEqual([]);
  expect(seen.failed, "a request failed").toEqual([]);
});

test("a failed read shows balance unavailable with the last good read, never a zero, and keeps the Explorer links", async ({ page, baseURL }) => {
  await stage(page, "funded"); // the last good read
  const staged = await stage(page, "down");
  expect(staged.status).toBe("unavailable");

  const seen = watchNetwork(page, baseURL);
  await page.goto("/proof-of-reserves");
  await page.waitForLoadState("networkidle");

  await expect(page.locator('[data-test="proof-of-reserves"]')).toHaveAttribute("data-reserves-status", "unavailable");
  await expect(banner(page).locator('[data-field="solvency"]')).toHaveText("Balance unavailable");
  await expect(banner(page).locator('[data-field="reserves"]')).toHaveText("Unavailable");
  await expect(banner(page).locator('[data-field="obligations"]')).toHaveText("Unavailable");
  await expect(banner(page).locator('[data-field="unavailable"]')).toBeVisible();
  await expect(banner(page).locator('[data-field="unavailable"]')).toContainText("This does not mean the reserves are empty.");
  await expect(banner(page).locator('[data-field="lastGood"]')).toContainText(/Last good read: \w+ \d+, \d{4} \d\d:\d\d:\d\d UTC\./);
  const lastGood = await banner(page).locator('[data-field="lastGood"] time').getAttribute("datetime");
  expect(Date.now() - Date.parse(lastGood), "the last good read is the one staged a moment ago").toBeLessThan(120_000);

  await expect(row(page)).toHaveAttribute("data-state", "unreadable");
  await expect(row(page).locator('[data-field="status"]')).toHaveText("Unavailable");
  await expect(row(page).locator('[data-field="unavailable"]')).toContainText("Balance unavailable");
  await expect(row(page).locator('[data-field="unavailable"]')).toContainText("This is not a zero balance.");
  await expect(row(page).locator('[data-field="prizePool"]')).toHaveCount(0);

  const text = await page.locator('[data-test="proof-of-reserves"]').innerText();
  expect(text, "a failed read rendered a zero").not.toMatch(/\$0\.00/);
  expect(text).not.toMatch(/Solvent|Undercollateralized/i);

  // The independent check survives the failure: both accounts link to Explorer.
  const pda = await row(page).getAttribute("data-contest-pda");
  const pool = await row(page).getAttribute("data-prize-pool-pda");
  const links = await row(page).locator('[data-field="links"] a').evaluateAll((as) => as.map((a) => a.href));
  expect(links.some((href) => href.startsWith(`https://explorer.solana.com/address/${pda}`))).toBe(true);
  expect(links.some((href) => href.startsWith(`https://explorer.solana.com/address/${pool}`))).toBe(true);

  expect(seen.rpc, "the browser called a Solana RPC").toEqual([]);
  expect(seen.failed, "a request failed").toEqual([]);
});

test("when no listed contest account is found the banner says unavailable, never Solvent at $0.00", async ({ page, baseURL }) => {
  // The provider ANSWERED, and said none of the accounts exists: what a read
  // of the wrong cluster looks like. Zero held against zero owed would total
  // "Solvent $0.00", which is a wrong number with a green badge on it.
  const staged = await stage(page, "absent");
  expect(staged.status).toBe("unavailable");
  expect(staged.provider_calls).toBe(1);

  const seen = watchNetwork(page, baseURL);
  await page.goto("/proof-of-reserves");
  await page.waitForLoadState("networkidle");

  await expect(page.locator('[data-test="proof-of-reserves"]')).toHaveAttribute("data-reserves-status", "unavailable");
  await expect(banner(page).locator('[data-field="solvency"]')).toHaveText("Balance unavailable");
  await expect(banner(page).locator('[data-field="unavailable"]')).toContainText(/listed contest accounts? was (not )?found\s+on chain/);
  await expect(banner(page).locator('[data-field="unavailable"]')).toContainText("This does not mean the reserves are empty.");
  await expect(row(page)).toHaveAttribute("data-state", "missing");

  const text = await page.locator('[data-test="proof-of-reserves"]').innerText();
  expect(text).not.toMatch(/\$0\.00/);
  expect(text).not.toMatch(/Solvent|Undercollateralized/i);
  expect(seen.rpc, "the browser called a Solana RPC").toEqual([]);
});

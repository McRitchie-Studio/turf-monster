const { test, expect } = require("@playwright/test");

// [e2e] The public pages that left Alpine for static Stimulus controllers.
//
// THE EARLY PRESS. A lazy controller drops a press made before its module
// registers. These controllers are static (imported by turf_stimulus.js and
// preloaded on every page), so each spec here presses AT ONCE: straight after
// goto, and straight after a Turbo visit renders the page, with no wait on the
// controller. A press that is lost fails the assertion that follows it.
// Signed out throughout: these are visitor pages.
//
// Every controller and logic module answers 300 ms late, so the specs bite: a
// preloaded module holds the page's load until it has run, while a lazy one is
// fetched only after the page has loaded, and a press in that window is lost.
test.beforeEach(async ({ page }) => {
  await page.route(/\/assets\/(?:controllers|turf)\/[\w-]+\.js/, async (route) => {
    await new Promise((resolve) => setTimeout(resolve, 300));
    await route.continue();
  });
});

// A Turbo visit that stays in this document, resolving once the new page's
// `selector` has rendered (not merely the old one's).
async function turboVisit(page, path, selector) {
  await page.evaluate((s) => {
    window.__sameDocument = true;
    document.querySelectorAll(s).forEach((el) => (el.__beforeVisit = true));
  }, selector);
  await page.evaluate((p) => window.Turbo.visit(p), path);
  await page.waitForFunction((s) => {
    const el = document.querySelector(s);
    return !!el && !el.__beforeVisit;
  }, selector);
  expect(await page.evaluate(() => window.__sameDocument)).toBe(true);
}

test.describe("how to play accordion", () => {
  const button = (page, name) => page.getByRole("button", { name, exact: true });
  const panel = (page, key) => page.locator(`[data-accordion-target="panel"][data-key="${key}"]`);

  test("a press straight after load opens one section at a time", async ({ page }) => {
    await page.goto("/help/how-to-play");
    await button(page, "Picks").click();
    await expect(panel(page, "picks")).toBeVisible();
    await expect(panel(page, "picks")).toContainText("Each contest shows a slate");
    await expect(page.locator('[data-accordion-target="icon"][data-key="picks"]')).toHaveClass(/rotate-180/);

    await button(page, "Scoring").click();
    await expect(panel(page, "scoring")).toBeVisible();
    await expect(panel(page, "picks")).toBeHidden();

    await button(page, "Scoring").click();
    await expect(panel(page, "scoring")).toBeHidden();
  });

  test("the keyboard opens a section", async ({ page }) => {
    await page.goto("/help/how-to-play");
    await button(page, "Payouts").focus();
    await page.keyboard.press("Enter");
    await expect(panel(page, "payouts")).toBeVisible();
    await page.keyboard.press("Space");
    await expect(panel(page, "payouts")).toBeHidden();
  });

  test("a press straight after a Turbo visit opens, and Back starts all closed", async ({ page }) => {
    await page.goto("/help");
    await turboVisit(page, "/help/how-to-play", '[data-studio-controller="accordion"]');
    await button(page, "Turf Scores").click();
    await expect(panel(page, "turfScores")).toBeVisible();

    await turboVisit(page, "/help", 'a[href="/help/how-to-play"]');
    await page.goBack();
    await expect(page).toHaveURL(/\/help\/how-to-play$/);
    await expect(panel(page, "turfScores")).toBeHidden();
  });
});

test.describe("card filters", () => {
  const visibleTeams = (page, league) => page.locator(`[data-team-card][data-league="${league}"]:visible`);

  test("teams: the NFL pill pressed straight after load narrows the grid", async ({ page }) => {
    await page.goto("/teams");
    await page.getByRole("button", { name: "NFL", exact: true }).click();
    await expect(visibleTeams(page, "fifa")).toHaveCount(0);
    await expect(visibleTeams(page, "nfl")).toHaveCount(32);
    await expect(page.locator('[data-card-filter-target="count"]')).toHaveText("32 teams");
    await expect(page.getByRole("button", { name: "NFL", exact: true })).toHaveAttribute("aria-pressed", "true");
    await expect(page.getByRole("button", { name: "All", exact: true })).toHaveClass(/btn-outline/);

    await page.getByPlaceholder("Search teams...").fill("buffalo");
    await expect(page.locator("[data-team-card]:visible")).toHaveCount(1);
    await expect(page.locator('[data-card-filter-target="count"]')).toHaveText("1 teams");
  });

  test("teams: a pill pressed straight after a Turbo visit filters, and Back starts unfiltered", async ({ page }) => {
    await page.goto("/help");
    await turboVisit(page, "/teams", '[data-studio-controller="card-filter"]');
    await page.getByRole("button", { name: "NFL", exact: true }).click();
    await expect(visibleTeams(page, "fifa")).toHaveCount(0);

    await turboVisit(page, "/help", 'a[href="/help/how-to-play"]');
    await page.goBack();
    await expect(page).toHaveURL(/\/teams$/);
    await expect(page.getByRole("button", { name: "All", exact: true })).toHaveAttribute("aria-pressed", "true");
    await expect(visibleTeams(page, "fifa")).not.toHaveCount(0);
  });

  test("players: a position pressed straight after load, and again after a Turbo visit", async ({ page }) => {
    await page.goto("/players");
    const total = await page.locator("[data-player-card]").count();
    expect(total).toBeGreaterThan(0);
    await expect(page.locator('[data-card-filter-target="count"]')).toHaveText(`${total} players`);

    await page.getByRole("button", { name: "Goalkeeper", exact: true }).click();
    const keepers = page.locator('[data-player-card]:visible');
    await expect(keepers).not.toHaveCount(0);
    for (const position of await keepers.evaluateAll((els) => els.map((e) => e.dataset.position))) {
      expect(position).toBe("Goalkeeper");
    }

    await turboVisit(page, "/players?from=turbo", '[data-studio-controller="card-filter"]');
    await page.getByRole("button", { name: "Forward", exact: true }).click();
    const forwards = page.locator('[data-player-card]:visible');
    await expect(forwards).not.toHaveCount(0);
    for (const position of await forwards.evaluateAll((els) => els.map((e) => e.dataset.position))) {
      expect(position).toBe("Forward");
    }
  });

  test("nfl players: a search typed straight after load narrows the roster", async ({ page }) => {
    await page.goto("/nfl-players?team=buffalo-bills");
    await page.getByPlaceholder("Search players...").fill("shakir");
    await expect(page.locator("[data-athlete-card]:visible")).toHaveCount(1);
    await expect(page.locator('[data-card-filter-target="count"]')).toHaveText("1 players");

    await turboVisit(page, "/nfl-players?team=buffalo-bills&from=turbo", '[data-studio-controller="card-filter"]');
    await page.getByPlaceholder("Search players...").fill("cook");
    await expect(page.locator("[data-athlete-card]:visible")).toHaveCount(1);
    await expect(page.locator("[data-athlete-card]:visible")).toContainText("James Cook");
  });
});

test.describe("team swatches", () => {
  test.use({ permissions: [ "clipboard-read", "clipboard-write" ] });

  test("hover shows the hex, a press straight after load copies it", async ({ page }) => {
    await page.goto("/teams");
    const swatch = page.locator('[data-team-card]', { hasText: "Buffalo Bills" }).locator('button[aria-label="Copy #00338D"]');
    const tip = swatch.locator('[data-swatch-copy-target="tip"]');

    await swatch.click();
    await expect(tip).toHaveText("Copied!");
    await expect(tip).toBeVisible();
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe("#00338D");

    await page.mouse.move(0, 0);
    await expect(tip).toBeHidden();
    await swatch.hover();
    await expect(tip).toBeVisible();
    await expect(tip).toHaveText("#00338D");
  });

  test("a press straight after a Turbo visit copies", async ({ page }) => {
    await page.goto("/help");
    await turboVisit(page, "/teams", '[data-studio-controller="swatch-copy"]');
    const swatch = page.locator('[data-team-card]', { hasText: "Buffalo Bills" }).locator('button[aria-label="Copy #C60C30"]');
    await swatch.click();
    await expect(swatch.locator('[data-swatch-copy-target="tip"]')).toHaveText("Copied!");
  });
});

test.describe("contract cost calculator", () => {
  // The dollars the calculator should show for `price`, from the lamports the
  // page hands its controller.
  async function expected(page, price) {
    return page.locator('[data-studio-controller="cost-calculator"]').evaluate((root, p) => {
      const perm = Number(root.dataset.costCalculatorPermLamportsValue) / 1e9;
      const float = Number(root.dataset.costCalculatorFloatLamportsValue) / 1e9;
      return {
        floatUsd: "$" + Math.round(float * p).toLocaleString(),
        permUsd: "~$" + Math.round(perm * p).toLocaleString()
      };
    }, price);
  }
  const figure = (page, name) => page.locator(`[data-cost-calculator-target="output"][data-figure="${name}"]`);

  test("prices at the default straight away, and a price typed straight after load reprices", async ({ page }) => {
    await page.goto("/contract");
    const at165 = await expected(page, 165);
    await expect(figure(page, "floatUsd")).toHaveText(at165.floatUsd);

    await page.locator('[data-cost-calculator-target="price"]').fill("200");
    const at200 = await expected(page, 200);
    await expect(figure(page, "floatUsd")).toHaveText(at200.floatUsd);
    await expect(figure(page, "permUsd")).toHaveText(at200.permUsd);
    await expect(figure(page, "permSol")).toHaveText(/^~\d+\.\d{3} SOL$/);
  });

  test("a price typed straight after a Turbo visit reprices, and Back starts at the default", async ({ page }) => {
    await page.goto("/help");
    await turboVisit(page, "/contract", '[data-studio-controller="cost-calculator"]');
    await page.locator('[data-cost-calculator-target="price"]').fill("300");
    await expect(figure(page, "floatUsd")).toHaveText((await expected(page, 300)).floatUsd);

    await turboVisit(page, "/help", 'a[href="/help/how-to-play"]');
    await page.goBack();
    await expect(page).toHaveURL(/\/contract$/);
    await expect(page.locator('[data-cost-calculator-target="price"]')).toHaveValue("165");
    await expect(figure(page, "floatUsd")).toHaveText((await expected(page, 165)).floatUsd);
  });
});

test.describe("drop unsubscribe", () => {
  test("the emailed link unsubscribes on arrival, on a full load and after a Turbo visit", async ({ page }) => {
    const stamp = Date.now();
    const res = await page.request.post("/test/seed_drop_signups", {
      data: { emails: [ `unsub-load-${stamp}@example.com`, `unsub-turbo-${stamp}@example.com` ] }
    });
    expect(res.ok()).toBe(true);
    const [ loadToken, turboToken ] = (await res.json()).unsubscribe_tokens;

    await page.goto(`/drop-signups/unsubscribe/${loadToken}`);
    await expect(page.locator('[data-test="drop-unsubscribe-done"]')).toBeVisible();

    await page.goto("/help");
    await page.evaluate((t) => window.Turbo.visit(`/drop-signups/unsubscribe/${t}`), turboToken);
    await expect(page.locator('[data-test="drop-unsubscribe-done"]')).toBeVisible();
  });
});

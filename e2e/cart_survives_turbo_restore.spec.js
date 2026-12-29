const { test, expect } = require("@playwright/test");
const { loginAdmin, reseed } = require("./helpers");

// The cart must come BACK with the picks you actually made.
//
// #board-config carries cartSelections, rendered server-side from the persisted
// cart entry, and selectionBoard() re-reads it on every init. Client picks never
// rewrote it, so a Turbo restoration visit replayed the cart as of the last
// SERVER RENDER — every pick made since page load silently gone.
//
// The boundary that makes this testable: only picks made since the last server
// render were lost. e2e/pick_slots_turbo_restore.spec.js works around it to this
// day with a deliberate page.reload() after picking, which re-renders the blob
// WITH the picks. This spec is the same journey with that reload DELETED — the
// one difference that separates a fixed build from a broken one.
test.setTimeout(60_000);

test.beforeEach(async ({ request }) => await reseed(request));

const CONTEST = "/contests/world-cup-2026";
const SLOTS = "#entry-sidebar div.overflow-y-auto > div";

async function pickSix(page, count = 6) {
  await page.goto(CONTEST);
  await page.waitForLoadState("networkidle");

  await page.evaluate(async (contest) => {
    const csrfToken = document.querySelector('meta[name="csrf-token"]')?.content;
    await fetch(`${contest}/clear_picks`, {
      method: "POST",
      headers: { "X-CSRF-Token": csrfToken, Accept: "application/json" },
    });
  }, CONTEST);
  await page.reload();
  await page.waitForLoadState("networkidle");

  const cards = page.locator(
    '[x-data*="selectionBoard"] button[role="checkbox"]:not([disabled])'
  );
  for (let i = 0; i < count; i++) {
    const blurOverlay = page.locator("div.fixed.inset-0.z-20.cursor-pointer");
    if (await blurOverlay.isVisible({ timeout: 300 }).catch(() => false)) {
      await blurOverlay.click();
    }
    await cards.nth(i).click();
    await expect(page.locator("body")).toContainText(`${i + 1} / 6`);
  }
}

// WAIT FOR THE NAVIGATION TO FINISH, NOT FOR THE URL TO FLIP.
//
// Turbo changes the URL at before-render, BEFORE the body swap and before the
// outgoing snapshot is filed, so waitForURL() alone returns mid-visit.
//
// USE THIS SPARINGLY AND ON PURPOSE. It is NOT a general "make it less flaky"
// wait -- on the leaveAndComeBack leg it hides the bug this whole file exists for
// (measured: with a settle there the spec passes with the module unimported). It
// belongs only where a leg puts TWO history traversals in flight at once, because
// two visits rendering concurrently resolve in nondeterministic order and file
// snapshots under the wrong URL -- the second failure mode written up in
// app/javascript/turbo_snapshot_cache.js, which no page-level fix closes.
//
// The forward leg below is that case, and it needs the wait to mean what it says:
// it claims "going forward caches the contest page a second time", and unsettled
// that second cache write never happened at all -- the forward visit was preempted
// before it rendered.
async function settle(page) {
  await page.evaluate(
    () =>
      new Promise((resolve) => {
        // The visit may already have finished during the round trip into the page,
        // in which case turbo:load has fired and waiting for another one would hang
        // until the spec timeout. navigator.currentVisit is Turbo's own record of a
        // visit in flight, and it is cleared when the visit completes.
        const visit =
          window.Turbo &&
          window.Turbo.session &&
          window.Turbo.session.navigator &&
          window.Turbo.session.navigator.currentVisit;
        if (!visit) return resolve();

        document.addEventListener("turbo:load", () => resolve(), { once: true });
        // Never let a missed event turn into a 30s spec timeout with no clue why.
        setTimeout(resolve, 3000);
      })
  );
}

async function leaveAndComeBack(page) {
  // A real Turbo visit and a real restoration visit. page.goto() is a full
  // browser load that never touches the snapshot cache, so it would pass
  // against the broken build.
  // DELIBERATELY NOT SETTLED. Back is pressed as soon as the URL flips, while the
  // outgoing snapshot is still unfiled -- that is the whole bug, and settling here
  // hides it completely: with a settle on this leg the spec passes even with
  // app/javascript/turbo_snapshot_cache.js unimported. Verified both ways.
  await page.getByRole("link", { name: "Rules" }).first().click();
  await page.waitForURL((u) => !u.pathname.startsWith("/contests"));
  await page.goBack();
  await page.waitForURL((u) => u.pathname.startsWith("/contests"));
}

test("a signed-in cart survives a Turbo back-navigation with NO reload first", async ({
  page,
}) => {
  await loginAdmin(page);
  await pickSix(page);

  await leaveAndComeBack(page);

  // The count alone is not the claim — six EMPTY slots would also count six.
  await expect(page.locator("body")).toContainText("6 / 6");
  await expect(page.locator(SLOTS)).toHaveCount(6);
  await expect(page.locator(`${SLOTS} >> text=Pick 1`)).toHaveCount(0);
});

test("the restored cart carries the picks themselves, not just the count", async ({
  page,
}) => {
  await loginAdmin(page);
  await pickSix(page);

  // allInnerTexts() does NOT auto-wait — it answers for the DOM as it stands.
  // Read it straight after a restoration visit and you get [] every time,
  // because Alpine has not re-rendered yet. Settle on the count first, or this
  // compares two empty arrays and passes against ANY build.
  await expect(page.locator(SLOTS)).toHaveCount(6);
  const before = await page.locator(SLOTS).allInnerTexts();
  expect(before.filter((t) => t.trim()).length).toBe(6);

  await leaveAndComeBack(page);

  await expect(page.locator(SLOTS)).toHaveCount(6);
  const after = await page.locator(SLOTS).allInnerTexts();

  const squash = (rows) => rows.map((t) => t.replace(/\s+/g, " ").trim());
  expect(squash(after)).toEqual(squash(before));
});

// A GUEST is the audience a `turbo-cache-control: no-cache` fix would have
// stranded: toggleSelection() returns early on !loggedIn, so their cart never
// reaches the server and a refetched page would have nothing to restore from.
// Carrying the state in the snapshot is what covers them, so it gets a test.
//
// AND IT RUNS UNDER THE LANE'S REAL REDUCED-MOTION DEFAULT. It used to call
// allowMotion(page) to park a finding from /tasks/make-reduced-motion-reach-specs;
// that opt-out is gone, because the bug it parked is fixed in
// app/javascript/turbo_snapshot_cache.js. Turbo files its snapshot one macrotask
// after turbo:before-cache and swaps the body on an unordered animation frame, so
// on a page this size the swap won and the snapshot was still unfiled when Back
// was pressed -- Turbo then went to the network and served the guest a fresh page
// with an empty cart. Turbo disables view transitions under reduced motion
// (turbo.js `prefersViewTransitions`), and it was their ~30ms of setup that had
// been hiding the race; the engine's ::view-transition-* rule never enters into it.
//
// DO NOT reintroduce allowMotion(page) on THIS test. Motion-on is the configuration
// in which this bug is invisible, so a green run under it says nothing about the
// bug. The motion-on TWIN at the bottom of this file proves a different claim: that
// Turf's page transition (config.page_transition_direction, whose render pause
// widens the window for a Back press) does not cost a guest the cart. Each leg
// proves its own claim, and neither stands in for the other.
//
// The forward-then-back leg at the bottom covers a SECOND, separate failure --
// Turbo filing the outgoing DOM under the wrong URL when a history traversal
// lands inside a render. Holding the render does not fix that one and is what
// exposes it. NOTHING here fixes it: both candidate fixes were built, measured
// and REJECTED (the write-up is in app/javascript/turbo_snapshot_cache.js -- a
// re-stamp corrects the cache key but leaves the renders landing out of order,
// and no-cache strands the guest this file exists to protect), so it is filed as
// /tasks/turbo-concurrent-visit-rendering. That is why the leg settles between
// its two traversals rather than asserting the hazard away.
// WHEN THIS TEST GOES RED, IT IS TELLING THE TRUTH. READ THIS BEFORE RE-RUNNING.
//
// This leg is the one that fails on a loaded runner, and on 2026-09-22 its red
// was read as a flake while a SIBLING red on the same job was read as a
// regression -- which nearly got a nine-member release reverted. So: what this
// red means was measured, and here is the answer.
//
// ITS RED IS A TRUE POSITIVE. The guest's cart really does not survive Back when
// the machine is slow. MEASURED on one isolated test-env stack, this leg alone:
//
//   unthrottled ................. 2/15 red
//   4x CPU throttle ............ 15/15 red
//   8x CPU throttle ............ 15/15 red
//
// and the failing page is not a mid-swap artifact -- it is the contest page
// carrying SIX EMPTY SLOTS ("Pick 1".."Pick 6", "Your Picks", counter 0 / 6): a
// fresh SERVER render with no cart, which is precisely the user-visible loss
// this file exists to catch. The CI failure on origin/release b5981d2 printed
// the same 3372-character body with the same empty-slot signature, so the local
// reproduction and the CI failure are the same event.
//
// THE RACE: Back is pressed as soon as the URL FLIPS, and Turbo flips the URL at
// before-render -- INSIDE the outgoing render, which app/javascript/turbo_snapshot_cache.js
// deliberately lengthens by one macrotask. Under load the restoration visit
// therefore starts while the Rules visit is still rendering, and the cart
// snapshot is never read. That is the SECOND failure mode written up in that
// module, filed as /tasks/turbo-concurrent-visit-rendering and knowingly NOT
// fixed. Pausing 400ms before Back is green 10/10 at 4x; pausing 50ms is red
// 10/10 -- so it is the outgoing RENDER that has to finish, not merely a tick.
//
// DO NOT "STABILISE" THIS BY WAITING FOR THE SWAP. Two candidate fixes were
// built and MEASURED and both were REJECTED, because each turns the guard into a
// rubber stamp. With `import "turbo_snapshot_cache"` REMOVED from
// app/javascript/application.js -- the bug fully restored -- both stayed green:
//
//   wait for the body swap before Back ........ 10/10 GREEN at 1x AND at 4x
//   assert the snapshot is filed, at turbo:render  8/8 GREEN at 1x AND at 4x
//
// Any wait long enough to clear the flake is also long enough to let Turbo's
// clone timer land, which is the very ordering the guard is checking. The flake
// window and the guard window are THE SAME WINDOW. There is no timing edit here
// that is both stable and discriminating; the remedy is the product bug.
//
// (The guard is weak even today, and that is worth knowing: with the module
// unimported the whole file reds only 3/10 unthrottled. A single green run has
// never been strong evidence that the restore works.)
//
// TELLING A FLAKE FROM A REAL FAILURE, the cheap way and the honest way:
//   cheap  -- compare the check's conclusion across two runs of the SAME commit
//             (gh api repos/<r>/commits/<sha>/check-runs?per_page=100).
//   honest -- reproduce it: run this file against an isolated test-env stack with
//             a CDP CPU throttle applied (Emulation.setCPUThrottlingRate rate 4).
//             Red at 4x and green unthrottled is this hazard, not a broken diff.
async function guestCartJourney(page) {
  await pickSix(page);

  await leaveAndComeBack(page);

  await expect(page.locator("body")).toContainText("6 / 6");
  await expect(page.locator(SLOTS)).toHaveCount(6);

  // FORWARD, then BACK again. The snapshot has to survive being RE-cached, not just
  // written once: going forward caches the contest page a second time, this time
  // from a DOM Alpine rebuilt out of the restored snapshot, and that second copy is
  // what this Back reads. An ordering fix that only covers the first cache write
  // passes everything above and fails here.
  //
  // The count carries the claim on this leg, and only on this leg: the assertions
  // above already proved on THIS page that six counted slots are six FILLED slots,
  // so what is left to establish is that the same cart came back a second time.
  await page.goForward();
  await page.waitForURL((u) => !u.pathname.startsWith("/contests"));
  await settle(page);
  await page.goBack();
  await page.waitForURL((u) => u.pathname.startsWith("/contests"));
  await settle(page);

  // TWO CLAIMS, AND THE SECOND ONE IS WHY THIS LEG EXISTS: the cart ARRIVES,
  // and then it STAYS.
  //
  // The failure mode here is a LATE swap. The restore lands correctly within a
  // few ms and is REPLACED about 200ms later by the page we came forward from.
  // Measured on the broken build: slots=6 at +4ms, then slots=0 from +208ms
  // through +3.9s, document.title "Turf Totals v1 - How It Works",
  // #entry-sidebar gone entirely. A plain toContainText GREENS all of that --
  // its first probe lands inside the good window, passes, and never looks
  // again. So a first-probe assertion cannot fail on this bug, which makes it
  // worthless here however strict its selector is.
  //
  // Hence: retry until the restore has landed (below), then SAMPLE for 1200ms
  // and keep the WORST reading. Order matters -- sampling from before the
  // restoration render completes would catch the legitimate mid-swap DOM and
  // report a false 0.
  await expect(page.locator(SLOTS)).toHaveCount(6);

  const settled = await page.evaluate(async (slots) => {
    const deadline = Date.now() + 1200;
    let sawSidebar = true;
    let sawRulesPage = false;
    while (Date.now() < deadline) {
      sawSidebar = sawSidebar && !!document.querySelector("#entry-sidebar");
      sawRulesPage = sawRulesPage || document.title.includes("How It Works");
      await new Promise((resolve) => setTimeout(resolve, 16));
    }
    return { sawSidebar, sawRulesPage, finalSlots: document.querySelectorAll(slots).length };
  }, SLOTS);

  // PAGE IDENTITY, sampled the whole way. The bug's signature is durable and
  // page-level -- #entry-sidebar gone and the Rules title in place, held for
  // seconds -- so these two catch it without being fooled by a one-frame
  // Alpine x-for rebuild trough, which does momentarily drop the slot count on
  // a HEALTHY restore and is not what this leg is about.
  expect(settled.sawSidebar, "#entry-sidebar vanished after the restore landed").toBe(true);
  expect(settled.sawRulesPage, "the Rules page was swapped in under the contest URL").toBe(false);

  // And the cart is still counted once the dust has settled, not merely on the
  // first probe.
  expect(settled.finalSlots, "the restored cart did not survive the settle").toBe(6);

  await expect(page.locator("body")).toContainText("6 / 6");
  await expect(page.locator(SLOTS)).toHaveCount(6);
}

test("a signed-out visitor's picks survive the same journey", async ({ page }) => {
  await guestCartJourney(page);
});

// THE TWIN, WITH MOTION ON (/tasks/turf-adopts-page-transitions). The gem's
// docs/PAGE_TRANSITIONS.md flags this journey: its render pause widens the window for
// a Back press inside a render. The contest page is a signing page (SigningCsp), so
// it is left by a full load, no Turbo render runs on its side of the journey, and the
// cart rides sessionStorage. The document mark below holds that fact: if a change ever
// puts this page back on Turbo visits, the mark survives and this goes red, and the
// window the gem warns of is open again.
test.describe("with motion on", () => {
  test.use({ contextOptions: { reducedMotion: "no-preference" } });

  test("a signed-out visitor's picks survive, and the page is left by a full load", async ({ page }) => {
    await page.goto(CONTEST);
    await page.evaluate(() => { window.__sameDocument = true; });
    await page.getByRole("link", { name: "Rules" }).first().click();
    await page.waitForURL((u) => !u.pathname.startsWith("/contests"));
    await page.waitForLoadState("load");
    expect(await page.evaluate(() => window.__sameDocument)).toBeUndefined();

    await guestCartJourney(page);
  });

  test("a signed-in cart survives the same journey", async ({ page }) => {
    await loginAdmin(page);
    await pickSix(page);
    await leaveAndComeBack(page);
    await expect(page.locator("body")).toContainText("6 / 6");
    await expect(page.locator(SLOTS)).toHaveCount(6);
    await expect(page.locator(`${SLOTS} >> text=Pick 1`)).toHaveCount(0);
  });
});

// THE LAST PICK'S SAVE IS STILL OPEN WHEN THE PLAYER LEAVES (task board-hold-spec-finds-cause).
//
// A pick shows at once and its POST /toggle_selection follows. The contest page is
// left by a full load, and a full load rejects every fetch that is still open. The
// board took the rejection for a refusal: it rolled the pick back and the
// selectionOrder watch stored the cart without it, a moment before the page went.
// Back read that stored cart and showed 5 / 6.
//
// Every other test here leaves after the save has answered only because the local
// server answers in milliseconds. CI's did not, once (run 52471251336, in
// e2e/board_hold_enters_once.spec.js). So this test holds the sixth save open at
// the route until the player has left, then lets it go on to the server.
//
// CONTROL (run on 2026-12-29 against this desk): on the build before the fix, this
// read 5 picks after Back on 10 runs of 10. With the rollback fixed and keepalive
// taken off the POST, Back read 6 and the SERVER held 5, on 3 runs of 3.
test("a pick whose save is still open when the player leaves is there after Back, and saved", async ({ page }) => {
  await loginAdmin(page);
  await pickSix(page, 5);
  // Five saves answered: the server and the page hold the same five picks.
  await page.waitForLoadState("networkidle");

  let release;
  const left = new Promise((resolve) => (release = resolve));
  await page.route("**/contests/*/toggle_selection", async (route) => {
    await left;
    await route.continue().catch(() => {});
  });

  // The sixth pick shows at once; its save is held open.
  const toggle = page.waitForRequest((r) => r.url().endsWith("/toggle_selection"));
  await page.locator('[x-data*="selectionBoard"] button[role="checkbox"]:not([disabled])').nth(5).click();
  await toggle;
  await expect(page.locator("body")).toContainText("6 / 6");
  const picked = await page.evaluate(() => {
    const board = Alpine.$data(document.querySelector('[x-data*="selectionBoard"]'));
    return board.selectionOrder.slice();
  });
  expect(picked).toHaveLength(6);

  await page.getByRole("link", { name: "Rules" }).first().click();
  await page.waitForURL((u) => !u.pathname.startsWith("/contests"));
  await page.waitForLoadState("load");
  release();
  await page.goBack();
  await page.waitForURL((u) => u.pathname.startsWith("/contests"));

  const shown = () =>
    page.evaluate(() => {
      const el = document.querySelector('[x-data*="selectionBoard"]');
      return el && window.Alpine && el._x_dataStack ? Alpine.$data(el).selectionOrder.slice() : null;
    });
  await expect.poll(shown, { message: "Back shows the cart the player left" }).toEqual(picked);

  // A reload is not a back/forward load, so the board reads the SERVER's cart.
  await expect
    .poll(
      async () => {
        await page.reload();
        await page.waitForFunction(() => !!window.Alpine && !!(document.querySelector('[x-data*="selectionBoard"]') || {})._x_dataStack);
        return (await shown()).slice().sort();
      },
      { message: "the server holds the same cart", timeout: 15000 }
    )
    .toEqual(picked.slice().sort());
});

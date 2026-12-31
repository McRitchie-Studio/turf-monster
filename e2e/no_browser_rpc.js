// THE MAINNET WALL, reproduced for a spec.
//
// On mainnet the public cluster endpoint answers 403 to any request that
// carries an `Origin` header, which is every request a page makes. A wallet
// flow that reaches for an RPC endpoint from the browser therefore fails
// there, and passes everywhere a test stubs that endpoint with a 200. So these
// specs do not stub it with a 200. `watchBrowserRpc` answers the way mainnet
// does and records what it refused:
//
//   · any request whose body is JSON-RPC, wherever it is going, and
//   · any POST that leaves the app's own origin.
//
// A flow is clean when the list is EMPTY, not when the flow survived the 403.
// Not a spec (no `.spec.js`), so the lane's count does not see this file.
async function watchBrowserRpc(page) {
  const refused = [];
  const appOrigin = () => {
    try {
      return new URL(page.url()).origin;
    } catch (_) {
      return null;
    }
  };

  await page.route("**/*", async (route) => {
    const request = route.request();
    if (request.method() !== "POST") return route.fallback();

    const body = request.postData() || "";
    const jsonRpc = /"jsonrpc"\s*:/.test(body);
    const origin = new URL(request.url()).origin;
    const leavesApp = appOrigin() !== null && origin !== appOrigin();
    if (!jsonRpc && !leavesApp) return route.fallback();

    const headers = await request.allHeaders();
    let method = null;
    try {
      method = JSON.parse(body).method || null;
    } catch (_) {}
    refused.push({ url: request.url(), method, origin: headers.origin || null });
    // The answer mainnet gives a browser.
    await route.fulfill({
      status: 403,
      contentType: "application/json",
      body: JSON.stringify({ jsonrpc: "2.0", error: { code: 403, message: "Access forbidden" }, id: 1 }),
    });
  });

  return refused;
}

module.exports = { watchBrowserRpc };

require "test_helper"
require "open3"
require "json"

# [unit] The username_rename intent's two halves, EXECUTED against the real view
# source.
#
# WHAT MAKES THIS FLOW DIFFERENT FROM contest_entry, and therefore what this file
# has to cover that its sibling does not:
#
#   1. IT IS NOT signOnly. A set_username transaction has exactly one signer — the
#      user — so the wallet MAY broadcast it, and on Solflare and Backpack it
#      does. walletOps then answers `wallet-broadcasts` with a signature and no
#      bytes to send. On desktop (runInline ignores signOnly entirely) and on
#      Phantom mobile (its send-side deeplink is deprecated) it answers
#      `app-broadcasts` with bytes and no signature. complete() must handle BOTH,
#      and the two branches share almost nothing, so both are driven here.
#
#   2. SOMETHING ELSE MAY ALREADY BE POSTING THE FINALIZE. On the inline
#      transport studio-engine's leveling modal is still awaiting the hook and
#      posts confirm_username itself; on the callback document it is gone and
#      complete() must post it. The discriminator is the presence of
#      window.tmUsernameRenameCaller, and getting it backwards either confirms a
#      rename twice or never confirms it at all — neither of which any
#      source-text assertion can see.
#
# ASSERTED BY RUNNING THE SHIPPED SOURCE, not a paraphrase of it.
class UsernameRenameIntentJsTest < ActiveSupport::TestCase
  PARTIAL = Rails.root.join("app/views/shared/_username_rename_intent.html.erb")

  # Pull the handler block out of the view verbatim.
  #
  # STARTS BELOW THE ERB TAG ON PURPOSE. The finalize URL is emitted from the
  # route helper (`<%%= confirm_username_account_path %%>`), which node cannot
  # parse — so the extraction begins at the first line after it. That is not a
  # gap in coverage: the URL is read at the CALL SITE, never by these handlers,
  # which take it through ctx.
  def handlers_source
    src = File.read(PARTIAL)
    start = src.index("window.tmUsernameRenameCaller = null;")
    finish = src.index("</script>")
    assert start, "could not find the caller ledger in the partial"
    assert finish && finish > start, "could not bound the handler block"
    slice = src[start...finish]
    assert_not_includes slice, "<%", "the extracted handler block must contain no ERB"
    slice
  end

  # Build a node world and run `script` in it.
  #
  # `authed_fetch:` false is THE CALLBACK DOCUMENT — authedFetch ships in a
  # deferred importmap module, so on the one page complete() actually runs on it
  # is simply not there.
  #
  # THE WORLD HAS NO SOLANA IN IT, ON PURPOSE. There is no `solanaWeb3`, no
  # `pollConfirmation` and no RPC URL on the body: the handlers used to reach
  # for all three, and a handler that still does throws a ReferenceError here.
  # Every request the handlers make is recorded with its URL, so a test can
  # assert that each one went to the app.
  #
  # `relay:` is what accounts#relay_username answers. `statuses:` are the
  # answers accounts#username_status gives, in order (the last one repeats).
  def run_js(script, caller_alive: false, authed_fetch: true, csrf_meta: "CSRF",
             relay: { "status" => "ok", "state" => "pending", "signature" => "SERVER_SIG" }, relay_status: 200,
             statuses: [{ "status" => "ok", "state" => "confirmed", "signature" => "SERVER_SIG" }],
             finalize_body: { "status" => "saved", "username" => "zed" }, finalize_status: 200,
             poll_limit_ms: 90_000)
    fetch_name = authed_fetch ? "authedFetch" : "fetch"

    caller_js =
      caller_alive ? "window.tmUsernameRenameCaller = { onProgress: function (l) { calls.push(['progress', l]); } };" : ""

    full = <<~JS
      global.window = global;
      var calls = [];
      var statuses = #{statuses.to_json};
      global.document = {
        body: { dataset: {} },
        // csrf_meta: nil is a document served WITHOUT csrf_meta_tags — which the
        // e2e server actually is, because it disables forgery protection.
        querySelector: function (sel) { return #{csrf_meta.nil? ? 'null' : "(sel.indexOf('csrf') !== -1 ? { content: #{csrf_meta.to_json} } : null)"}; }
      };
      function respond(status, body) {
        return Promise.resolve({ status: status, ok: status >= 200 && status < 300,
                                 json: function () { return Promise.resolve(body); } });
      }
      window.#{fetch_name} = function (u, o) {
        calls.push(['fetch', u, o]);
        if (u === '/account/relay_username') return respond(#{relay_status}, #{relay.to_json});
        if (u === '/account/username_status') {
          return respond(200, statuses.length > 1 ? statuses.shift() : statuses[0]);
        }
        if (#{finalize_status} === 401) {
          return #{authed_fetch ? 'Promise.resolve(null)' : 'respond(401, {})'};
        }
        return respond(#{finalize_status}, #{finalize_body.to_json});
      };
      window.tmUsernameRenameRelayUrl = '/account/relay_username';
      window.tmUsernameRenameStatusUrl = '/account/username_status';
      window.tmRenamePollIntervalMs = 1;
      window.tmRenamePollLimitMs = #{poll_limit_ms};
      // The gem's codec, stubbed at its PUBLIC surface only — base58 itself has
      // its own suite in solana-studio. What is under test here is whether these
      // handlers convert in the right DIRECTION at each end.
      window.SolanaStudio = { walletTransport: { base58: {
        encode: function (bytes) { return 'B58<' + Array.from(bytes).join(',') + '>'; },
        decode: function (s) { return new Uint8Array(String(s).replace(/^B58</, '').replace(/>$/, '').split(',').map(Number)); }
      } } };
      console.log = function () {};
      #{handlers_source}
      #{caller_js}
      var RESULT;
      (async function () {
        try { RESULT = { ok: true, value: await (#{script}) }; }
        catch (e) { RESULT = { ok: false, message: e.message }; }
        RESULT.calls = calls;
        process.stdout.write(JSON.stringify(RESULT));
      })();
    JS

    stdout, stderr, status = Open3.capture3("node", "--eval", full)
    assert status.success?, "node failed: #{stderr}"
    JSON.parse(stdout)
  end

  def posts(result, url)
    result["calls"].select { |c| c.first == "fetch" && c[1] == url }
  end

  def body_of(call)
    JSON.parse(call[2]["body"])
  end

  # --- prepare -------------------------------------------------------------

  test "prepare returns only values that survive being written to storage" do
    # THE CONTRACT THE REDIRECT TRANSPORT IMPOSES: this return value is
    # serialised to localStorage verbatim. Anything here that is not JSON would
    # arrive on the other side as {} and the rename would fail after the user
    # had already approved it.
    result = run_js("window.tmPrepareUsernameRename({ challenge: 'AQID', token: 'T' })")

    assert result["ok"], result["message"]
    state = result["value"]
    assert_equal JSON.parse(state.to_json), state, "everything prepare returns must round-trip through JSON"
    assert_equal ["transaction"], state.keys
    # base64 "AQID" is bytes 1,2,3 — proving the base64→base58 hop actually ran,
    # in that direction. The server speaks base64; every wallet deeplink
    # protocol speaks base58.
    assert_equal "B58<1,2,3>", state["transaction"]
  end

  test "prepare refuses a challenge the server never sent" do
    # walletOps is awaiting a promise. Returning undefined here would read as a
    # successfully prepared rename and send the user to a wallet with nothing to
    # sign — the same silent-undefined shape the entry intent's 401 test pins.
    result = run_js("window.tmPrepareUsernameRename({ token: 'T' })")

    refute result["ok"], "a missing challenge must reject, not resolve"
    assert_match(/could not save username/i, result["message"])
  end

  test "prepare makes no network call at all" do
    # THE ABSENCE THAT MATTERS. accounts#update_username already minted the
    # challenge and the signed token before the hook was called, so prepare has
    # nothing to mint. That is why this flow needs no outstanding-prepare ledger
    # to retire on a rejected signature, unlike contest_entry — and if a server
    # round trip ever appears here, that reasoning stops holding.
    result = run_js("window.tmPrepareUsernameRename({ challenge: 'AQID', token: 'T' })")

    assert result["ok"], result["message"]
    assert_empty result["calls"], "prepare must not touch the network"
  end

  # --- complete: the two send strategies -----------------------------------

  def complete_call(strategy:, signature: nil, signed: nil, ctx_csrf: "CTX_CSRF")
    payload = { sendStrategy: strategy, signature: signature, signedTransaction: signed }.to_json
    ctx = { token: "TOK", finalizeUrl: "/account/confirm_username", csrfToken: ctx_csrf }.to_json
    "window.tmCompleteUsernameRename(#{ctx}, #{payload}, { transaction: 'B58<1,2,3>' })"
  end

  test "app-broadcasts: the SERVER sends the bytes; the page hands them over untouched" do
    # Every desktop rename and every Phantom mobile rename lands here.
    result = run_js(complete_call(strategy: "app-broadcasts", signed: "B58<9,8,7>"))

    assert result["ok"], result["message"]
    assert_equal "SERVER_SIG", result["value"]["proof"], "the proof is the signature the server names"

    relay = posts(result, "/account/relay_username")
    assert_equal 1, relay.length, "one relay per rename"
    assert_equal({ "token" => "TOK", "signed_tx" => "B58<9,8,7>", "encoding" => "base58" }, body_of(relay.first),
                 "the wallet's base58 goes up as the wallet returned it; the server decodes and judges it")
    assert_equal "CSRF", relay.first[2]["headers"]["X-CSRF-Token"]
  end

  test "wallet-broadcasts: the page reports the wallet's signature and the server sends nothing" do
    # Solflare and Backpack take signAndSendTransaction on the redirect
    # transport. The relay carries no bytes, so there is nothing to re-send.
    result = run_js(complete_call(strategy: "wallet-broadcasts", signature: "WALLET_SIG"))

    assert result["ok"], result["message"]
    relay = posts(result, "/account/relay_username")
    assert_equal({ "token" => "TOK", "signature" => "WALLET_SIG" }, body_of(relay.first))
    refute body_of(relay.first).key?("signed_tx")
  end

  test "every request these handlers make goes to the app: no Solana RPC call" do
    # THE DEFECT THIS FILE NOW GUARDS. The page used to build a web3.js
    # Connection on the URL the layout handed it and call sendRawTransaction and
    # getSignatureStatuses itself. On mainnet that endpoint answers 403 to a
    # browser. The world above has no solanaWeb3 and no RPC URL, so a handler
    # that reached for either would have thrown already; this asserts the
    # positive half, on both strategies and both documents.
    [
      run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>")),
      run_js(complete_call(strategy: "wallet-broadcasts", signature: "SIG"), authed_fetch: false),
      run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>"), caller_alive: true,
             statuses: [{ "state" => "pending" }, { "state" => "pending" }, { "state" => "confirmed", "signature" => "S" }])
    ].each do |result|
      assert result["ok"], result["message"]
      urls = result["calls"].select { |c| c.first == "fetch" }.map { |c| c[1] }
      assert urls.any?
      assert urls.all? { |u| u.start_with?("/account/") }, "a request left the app: #{urls.inspect}"
      refute(urls.any? { |u| u.match?(/https?:|solana|rpc/i) })
    end
  end

  # --- complete: the confirmation wait -------------------------------------

  test "pending asks the server again until the chain confirms" do
    result = run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>"),
                    statuses: [{ "state" => "pending" }, { "state" => "pending" },
                               { "state" => "confirmed", "signature" => "LANDED_SIG" }])

    assert result["ok"], result["message"]
    assert_equal "LANDED_SIG", result["value"]["proof"]
    status = posts(result, "/account/username_status")
    assert_equal 3, status.length
    assert_equal({ "token" => "TOK" }, body_of(status.first), "the poll names the rename by its token and nothing else")
  end

  test "a relay that already answers confirmed is not polled" do
    result = run_js(complete_call(strategy: "wallet-broadcasts", signature: "SIG"),
                    relay: { "status" => "ok", "state" => "confirmed", "signature" => "SIG" })

    assert result["ok"], result["message"]
    assert_empty posts(result, "/account/username_status")
  end

  test "failed is terminal: the page says so and does not finalize" do
    result = run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>"),
                    statuses: [{ "state" => "failed", "message" => "Solana refused this rename, so your name did not change. Please try again." }])

    refute result["ok"]
    assert_match(/refused this rename/, result["message"])
    assert_empty posts(result, "/account/confirm_username"), "a failed rename must never be posted as a proof"
  end

  test "expired is terminal: the page says so and does not finalize" do
    result = run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>"),
                    statuses: [{ "state" => "pending" }, { "state" => "expired", "message" => "The rename was not sent in time, so your name did not change. Please try again." }])

    refute result["ok"]
    assert_match(/not sent in time/, result["message"])
    assert_empty posts(result, "/account/confirm_username")
  end

  test "a relay the server refuses surfaces the server's sentence and nothing is polled" do
    result = run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>"), relay_status: 422,
                    relay: { "status" => "error", "state" => "refused",
                             "message" => "That transaction did not match your rename, so it was not sent. Please start the rename again." })

    refute result["ok"]
    assert_match(/did not match your rename/, result["message"])
    assert_empty posts(result, "/account/username_status")
  end

  test "the deadline tells the user the rename will still land, and not to retry" do
    # A rename that outlives this page's patience is finished by the server's
    # reconciler, so the old "check the explorer" was both wrong and the reason
    # people renamed twice.
    result = run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>"),
                    statuses: [{ "state" => "pending" }], poll_limit_ms: 30)

    refute result["ok"]
    assert_match(/still confirming/, result["message"])
    assert_match(/no need to try again/, result["message"])
    assert_empty posts(result, "/account/confirm_username")
  end

  test "wallet-broadcasts with no signature is refused rather than posted empty" do
    result = run_js(complete_call(strategy: "wallet-broadcasts"))

    refute result["ok"]
    assert_match(/did not return a signature/i, result["message"])
  end

  test "app-broadcasts with no signed transaction is refused rather than sent empty" do
    result = run_js(complete_call(strategy: "app-broadcasts"))

    refute result["ok"]
    assert_match(/did not return a signed transaction/i, result["message"])
  end

  test "the branch is on the declared strategy, not on which field is populated" do
    # THE BUG THIS PINS. A redirect signTransaction response can carry BOTH a
    # signature and the bytes. Sniffing for `result.signature` would read that as
    # a completed broadcast and never hand the bytes to the server, leaving a
    # signed transaction that never reaches the chain.
    result = run_js(complete_call(strategy: "app-broadcasts", signature: "DECOY", signed: "B58<4,5,6>"))

    assert result["ok"], result["message"]
    relay = body_of(posts(result, "/account/relay_username").first)
    assert_equal "B58<4,5,6>", relay["signed_tx"], "app-broadcasts must relay the bytes, even with a signature present"
    refute relay.key?("signature")
  end

  # --- complete: who posts the finalize ------------------------------------

  test "the callback document posts the finalize itself and names where to land" do
    # The engine's leveling modal died with the page that started the rename.
    # If complete() does not post confirm_username here, nothing does: the
    # rename is on-chain and never mirrored to the database.
    result = run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>"),
                    caller_alive: false)

    assert result["ok"], result["message"]
    post = posts(result, "/account/confirm_username").first
    assert post, "the callback document must post the finalize"
    assert_equal({ "token" => "TOK", "proof" => "SERVER_SIG" }, body_of(post))
    assert_equal "CSRF", post[2]["headers"]["X-CSRF-Token"],
                 "this document's own meta tag is the PRIMARY source — it cannot be stale"

    assert_equal "/account", result["value"]["redirect"],
                 "studio-engine's callback navigates to result.value.redirect and falls back to '/'"
  end

  test "the inline transport leaves the finalize to the engine that is still awaiting it" do
    # THE DOUBLE-CONFIRM THIS PREVENTS. studio-engine's levelingActionModal posts
    # finalize_url the moment the hook resolves. Posting it here as well would
    # confirm the same rename twice.
    result = run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>"),
                    caller_alive: true)

    assert result["ok"], result["message"]
    assert_equal "SERVER_SIG", result["value"]["proof"]
    assert_nil result["value"]["redirect"], "the inline path is not navigating anywhere — the modal is still open"
    assert_empty posts(result, "/account/confirm_username"),
                 "the engine posts confirm_username on this transport; doing it here too confirms twice"
  end

  test "the inline transport still gets its progress copy" do
    result = run_js(complete_call(strategy: "app-broadcasts", signed: "B58<1,2,3>"),
                    caller_alive: true)

    progress = result["calls"].select { |c| c.first == "progress" }.map { |c| c[1] }
    assert_includes progress, "Confirming…"
  end

  test "the finalize surfaces the server's own refusal" do
    result = run_js(complete_call(strategy: "wallet-broadcasts", signature: "SIG"),
                    finalize_body: { "status" => "error", "message" => "Rename expired — please try again." })

    refute result["ok"]
    assert_equal "Rename expired — please try again.", result["message"]
  end

  test "a finalize that answers anything but saved is refused" do
    # THE SHAPE THE ENGINE CHECKS, mirrored. accounts#confirm_username answers
    # { status: "saved" }; treating a 200 with any other status as success is how
    # a failed rename reports itself as done.
    result = run_js(complete_call(strategy: "wallet-broadcasts", signature: "SIG"),
                    finalize_body: { "username" => "zed" })

    refute result["ok"]
    assert_match(/couldn't complete the step/i, result["message"])
  end

  # --- complete: the callback document, with nothing loaded ----------------

  test "complete runs on a document with no authedFetch and no importmap module at all" do
    # THE REGRESSION THIS FILE EXISTS FOR, and it is the exact incident shape the
    # contest-entry flow already paid for once. authedFetch ships in the DEFERRED
    # importmap module solana_utils.js, and studio-engine's phantom_callback view
    # dispatches from a bare inline script during body parse — so on the ONE
    # document complete() actually runs on, it does not exist. A direct call
    # throws a TypeError after the user has approved in their wallet and after
    # resume() consumed the journal, leaving nothing to retry. The relay, the
    # status poll and the finalize all go through plain fetch here.
    result = run_js(complete_call(strategy: "wallet-broadcasts", signature: "SIG"),
                    authed_fetch: false, statuses: [{ "state" => "pending" }, { "state" => "confirmed", "signature" => "SIG" }])

    assert result["ok"], result["message"]
    assert_equal "SIG", result["value"]["proof"]
    assert_equal "/account", result["value"]["redirect"]
    assert_equal 1, posts(result, "/account/relay_username").length
    assert_equal 2, posts(result, "/account/username_status").length
    assert_equal 1, posts(result, "/account/confirm_username").length
  end

  test "a 401 on the callback document rejects rather than reporting a saved rename" do
    # Plain fetch answers a 401 Response where authedFetch answers falsy. The
    # normalisation in tmRenameFetch is what keeps `if (!resp)` meaning the same
    # thing on both documents; without it an expired session reads as a save.
    result = run_js(complete_call(strategy: "wallet-broadcasts", signature: "SIG"),
                    authed_fetch: false, finalize_status: 401)

    refute result["ok"], "a 401 must reject, not resolve"
    assert_match(/session expired/i, result["message"])
  end

  # --- the CSRF token: live tag first, the caller's as a fallback ----------

  test "a document with no csrf meta tag falls back to the token the caller journalled" do
    # EARNED, NOT DEFENSIVE. The first cut read the meta tag and nothing else, on
    # the reasoning that a session-bound token is always present. The e2e then
    # posted the finalize with an EMPTY header — its server disables forgery
    # protection, so csrf_meta_tags emits nothing at all (measured: the tag is
    # absent on '/' there too). An empty header would 422 a rename that is
    # already on-chain, which is the one failure this flow cannot retry.
    result = run_js(complete_call(strategy: "wallet-broadcasts", signature: "SIG"), csrf_meta: nil)

    assert result["ok"], result["message"]
    result["calls"].select { |c| c.first == "fetch" }.each do |post|
      assert_equal "CTX_CSRF", post[2]["headers"]["X-CSRF-Token"], "#{post[1]} went out without the journalled token"
    end
  end

  test "with neither source the header is empty rather than the string undefined" do
    # A literal "undefined" in the header is worse than an empty one: it reads as
    # a real token in a log and fails the same way.
    result = run_js(complete_call(strategy: "wallet-broadcasts", signature: "SIG", ctx_csrf: nil),
                    csrf_meta: nil)

    post = result["calls"].find { |c| c.first == "fetch" }
    assert_equal "", post[2]["headers"]["X-CSRF-Token"]
  end
end

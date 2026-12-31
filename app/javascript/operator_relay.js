// The operator's vault actions (pause, unpause, vault init), after the wallet
// has signed: hand the signed wire to the server, then ask the server what
// became of it.
//
// THIS PAGE MAKES NO SOLANA RPC CALL. /admin/vault_state and /admin/vault_init
// used to send the signed wire themselves and wait for a confirmation, against
// an endpoint the server rendered into the page. On mainnet the only endpoint
// a browser can be given answers 403 to any request that carries an Origin
// header, so the emergency pause was signed and never sent. The server sends
// now (Solana::OperatorRelay, through Admin::OperatorRelayActions) and reads
// the chain; this file only posts to the app's own origin.
//
// EVERY ANSWER IS A STATE, AND EVERY STATE IS SHOWN. There is no waiting
// state that can end quietly: the server names one of
//
//   not_sent  sent_unconfirmed  send_unclear  confirmed  failed  expired
//   status_unread
//
// and a request that fails before the server answers is named here in the
// same vocabulary (a relay that got no answer is `send_unclear`, a read that
// got none is `status_unread`). A transaction that stays unconfirmed is
// reported as overdue after 30 seconds, and the read goes on.

(function () {
  "use strict";

  var TERMINAL = { confirmed: true, failed: true, expired: true, not_sent: true };

  var NEXT = {
    not_sent: "Nothing left the server. You can build and sign again now.",
    sent_unconfirmed: "Reading the chain every few seconds.",
    send_unclear: "Reading the chain every few seconds.",
    confirmed: "Verifying on the server, then reloading.",
    failed: "The vault did not change. Fix the cause, then build and sign again.",
    expired: "It can no longer land. Build and sign again.",
    status_unread: "The transaction may have landed. The read is retried every few seconds; " +
      "reload this page to read the vault itself."
  };

  function setting(name, fallback) {
    var value = window[name];
    return typeof value === "number" ? value : fallback;
  }

  // POST to the app's own origin. Never throws: a request with no usable
  // answer comes back as `unanswered`, a state the caller has to show.
  async function post(url, body, csrfToken, unanswered) {
    var response;
    try {
      response = await fetch(url, {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-CSRF-Token": csrfToken, "Accept": "application/json" },
        credentials: "same-origin",
        redirect: "manual",
        body: JSON.stringify(body)
      });
    } catch (error) {
      return { state: unanswered, message: "The request to this app failed (" + (error && error.message ? error.message : "network error") + ")." };
    }

    var data = null;
    try {
      data = await response.json();
    } catch (_) {}
    if (data && typeof data.state === "string") return data;

    return {
      state: unanswered,
      message: "This app answered HTTP " + response.status + " with no transaction state" +
        (response.status === 0 || response.type === "opaqueredirect" ? " (signed out, or no longer an admin)." : ".")
    };
  }

  // Paint one answer into the panel (admin/shared/_operator_relay_panel).
  function render(panel, answer, extra) {
    if (!panel || !answer) return;
    extra = extra || {};
    var state = answer.state || "status_unread";

    panel.hidden = false;
    panel.dataset.relayState = state;
    panel.querySelectorAll("[data-relay-badge]").forEach(function (badge) {
      badge.hidden = badge.dataset.relayBadge !== state;
    });

    var set = function (selector, text) {
      var el = panel.querySelector(selector);
      if (el) el.textContent = text || "";
    };
    var show = function (selector, visible) {
      var el = panel.querySelector(selector);
      if (el) el.hidden = !visible;
    };

    set("[data-relay-message]", answer.message);
    set("[data-relay-signature]", answer.tx_signature);
    show("[data-relay-signature-row]", !!answer.tx_signature);

    var chainError = answer.detail || (answer.chain_error ? JSON.stringify(answer.chain_error) : "");
    set("[data-relay-error]", chainError);
    show("[data-relay-error-row]", !!chainError);

    var next = extra.next || NEXT[state] || "";
    if (extra.overdueSeconds) {
      next = "Still not confirmed after " + extra.overdueSeconds + " seconds. It can land until its blockhash lapses. " +
        "You may build and sign a fresh one now: if both land, the second has no further effect.";
    }
    set("[data-relay-next]", next);
  }

  // Hand the signed wire to the server, then read its fate until the server
  // names a final state. Resolves with the last answer. `onState(answer,
  // extra)` is called for EVERY answer, the first included.
  async function sendAndWatch(options) {
    var onState = typeof options.onState === "function" ? options.onState : function () {};
    var intervalMs = setting("tmOperatorRelayPollIntervalMs", 2000);
    var overdueMs = setting("tmOperatorRelayOverdueMs", 30000);
    var giveUpMs = setting("tmOperatorRelayGiveUpMs", 6 * 60 * 1000);

    var answer = await post(options.relayUrl, { relay_ticket: options.ticket, signed_tx: options.signedTx },
      options.csrfToken, "send_unclear");
    onState(answer, {});

    var started = Date.now();
    while (!TERMINAL[answer.state]) {
      await new Promise(function (resolve) { setTimeout(resolve, intervalMs); });
      var elapsed = Date.now() - started;

      var read = await post(options.statusUrl, { relay_ticket: options.ticket }, options.csrfToken, "status_unread");
      // The signature is known from the first answer; a read that failed
      // must not blank it on the panel.
      if (!read.tx_signature && answer.tx_signature) read.tx_signature = answer.tx_signature;
      answer = read;
      if (TERMINAL[answer.state]) {
        onState(answer, {});
        break;
      }

      if (elapsed >= giveUpMs) {
        onState(answer, {
          stopped: true,
          next: "Stopped reading after " + Math.round(elapsed / 1000) + " seconds with no final state. " +
            "Reload this page to read the vault itself before you act again."
        });
        answer.stopped = true;
        break;
      }
      onState(answer, elapsed >= overdueMs ? { overdueSeconds: Math.round(elapsed / 1000) } : {});
    }

    return answer;
  }

  window.operatorRelay = { sendAndWatch: sendAndWatch, render: render };
})();

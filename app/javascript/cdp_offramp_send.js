// Phantom-mode offramp USDC send (docs/CDP_RAMP_INTEGRATION.md §10).
//
// Mirrors the entry/lock_contest sign flow: the SERVER builds the transaction
// (single source of truth for destination resolution + amount — the client
// never dictates either; /cdp/offramp/prepare_send cross-checks the optional
// toAddress/amountBaseUnits expectations against its own row), Phantom signs,
// the SERVER cosigns AND BROADCASTS, and the server reads the outcome.
//
// The cosign hop exists because the HOUSE is the fee payer on this wire
// (phantom-cashout-needs-sol): a player holding USDC and zero SOL could not
// otherwise withdraw at all. Phantom fills its own signature slot, the admin
// slot stays empty until /cdp/offramp/cosign_send fills it — which is why the
// Phantom-signed tx is serialized with requireAllSignatures:false before it is
// sent up.
//
// THIS PAGE MAKES NO SOLANA RPC CALL. It used to take the cosigned bytes back
// and send them itself (a web3.js Connection, sendRawTransaction, then a
// getSignatureStatuses poll) against the endpoint the layout handed every
// visitor. On mainnet that was the public cluster endpoint, which answers 403
// to any request carrying an Origin header: the cash-out was signed by the
// player, signed by the house, claimed on the server, and never sent. The
// keyed provider cannot be given to a browser, so the server sends the wire
// through its own provider inside cosign_send, and this page asks the server
// what became of it (/cdp/offramp/send_status). The cosigned bytes never come
// back here.
//
// Usage (offramp return page / cash-out prompt):
//   const sig = await window.buildAndSendOfframpUsdcTransfer({
//     partnerUserRef: ref,            // required — identifies the ramp row
//     toAddress: addr,                // optional cross-check (display value)
//     amountBaseUnits: 19000000,      // optional cross-check (display value)
//     onStatus: (msg) => {...}        // optional progress callback
//   });
// Resolves with the tx signature string; throws Error on any failure
// (caller renders the message — copy must include the 30-minute rule).
export async function buildAndSendOfframpUsdcTransfer(opts) {
  opts = opts || {};
  var partnerUserRef = opts.partnerUserRef;
  if (!partnerUserRef) throw new Error("partnerUserRef is required");
  var onStatus = typeof opts.onStatus === "function" ? opts.onStatus : function () {};

  var provider = window.solana;
  if (!provider || !provider.isPhantom) {
    throw new Error("Phantom wallet is required to send this cash-out.");
  }

  var csrfToken = document.querySelector('meta[name="csrf-token"]');
  csrfToken = csrfToken ? csrfToken.content : null;
  var fetcher = window.authedFetch || window.fetch;
  var postJson = async function (url, body) {
    var resp = await fetcher(url, {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-CSRF-Token": csrfToken },
      body: JSON.stringify(body),
    });
    if (!resp) throw new Error("Session expired - please sign in again."); // authedFetch handled 401/429
    var data = await resp.json().catch(function () { return {}; });
    if (!resp.ok) throw new Error(data.error || resp.statusText || "Request failed");
    return data;
  };

  // 1. Server resolves the Coinbase destination + builds the unsigned tx.
  onStatus("Preparing the transfer...");
  var prep = await postJson("/cdp/offramp/prepare_send", {
    partner_user_ref: partnerUserRef,
    to_address: opts.toAddress,
    amount_base_units: opts.amountBaseUnits,
  });

  // 2. Phantom signs — it must hold the ramp's source wallet.
  var resp = await provider.connect();
  var connected = resp.publicKey.toBase58();
  if (prep.wallet_address && connected !== prep.wallet_address) {
    throw new Error(
      "Wrong wallet connected. Switch Phantom to " + prep.wallet_address.substring(0, 8) + "... and retry."
    );
  }

  onStatus("Approve the transfer in your wallet...");
  var txBytes = Uint8Array.from(atob(prep.serialized_tx), function (c) { return c.charCodeAt(0); });
  var tx = solanaWeb3.Transaction.from(txBytes);
  if (window.confirmSolanaNetworkIntent) {
    await window.confirmSolanaNetworkIntent({ action: "Cash out USDC" });
  }
  var signed = await provider.signTransaction(tx);

  // 3. Server cosigns the admin (fee payer) slot, then BROADCASTS.
  //    requireAllSignatures:false — the admin slot is still empty here, so a
  //    default serialize() would throw rather than hand us the bytes to send
  //    up. The server re-derives the destination and amount itself and refuses
  //    any wire that is not the cash-out it prepared, so this round trip cannot
  //    widen what gets signed. It answers with the transaction's signature and
  //    `state: "pending"`; the bytes stay on the server.
  onStatus("Sending USDC to Coinbase...");
  var wireToCosign = btoa(
    String.fromCharCode.apply(null, signed.serialize({ requireAllSignatures: false }))
  );
  var sent = await postJson("/cdp/offramp/cosign_send", {
    partner_user_ref: partnerUserRef,
    signed_tx: wireToCosign,
  });

  // 4. Confirmation — the server reads the chain, this page asks the server.
  //    Three terminal states. `confirmed`: the server has verified and
  //    recorded the send and nudged the Coinbase status poll, so there is no
  //    separate report step any more. `failed` and `expired`: no USDC moved,
  //    and the server's sentence says so.
  //
  //    THE DEADLINE IS NOT A FAILURE. A send that outlives this page's wait is
  //    still settled by the server (Cdp::OfframpRelayVerifyJob), and a second
  //    cash-out built while the first may still land is exactly the double
  //    send the server refuses. So the copy says: do not send it again.
  onStatus("Waiting for Solana confirmation...");
  var intervalMs = window.tmOfframpPollIntervalMs || 2000;
  var deadline = Date.now() + (window.tmOfframpPollLimitMs || 90000);
  var answer = sent || {};
  for (;;) {
    if (answer.state === "confirmed") break;
    if (answer.state === "failed" || answer.state === "expired") {
      throw new Error(answer.message || "The transfer did not go through. Please start the cash-out again.");
    }
    if (Date.now() >= deadline) {
      throw new Error(
        "Your transfer is still confirming on Solana. Please do not send it again: " +
          "this cash-out updates on its own once the transfer lands."
      );
    }
    await new Promise(function (resolve) { setTimeout(resolve, intervalMs); });
    answer = await postJson("/cdp/offramp/send_status", { partner_user_ref: partnerUserRef });
  }

  return answer.tx_signature || sent.tx_signature;
}

window.buildAndSendOfframpUsdcTransfer = buildAndSendOfframpUsdcTransfer;

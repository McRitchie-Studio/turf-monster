module Cdp
  # The offramp SEND half of §10 (docs/CDP_RAMP_INTEGRATION.md) — after the
  # poll job discovers to_address, the user has ~30 minutes to move the USDC.
  # Three same-origin authedFetch POSTs, all keyed on partner_user_ref and
  # scoped to the viewer's own offramp rows:
  #
  #   POST /cdp/offramp/confirm_send  — managed (web2): the FRESH explicit
  #        user confirmation; stamps confirmed_at + enqueues OfframpSendJob.
  #        The server NEVER moves managed funds without this click.
  #   POST /cdp/offramp/prepare_send  — Phantom (web3): server builds the
  #        unsigned USDC transfer (single source of truth for destination
  #        resolution + amount — the client never dictates either). The HOUSE
  #        is the fee payer on that wire, so a Phantom player holding USDC and
  #        zero SOL can still withdraw (phantom-cashout-needs-sol).
  #   POST /cdp/offramp/cosign_send   — Phantom (web3): validates the
  #        Phantom-signed wire against what THIS server prepared, fills the
  #        admin (fee payer) signature slot, simulates the result, claims the
  #        row, and BROADCASTS it through the app's own RPC provider. The
  #        browser is handed the signature, never the bytes, and makes no
  #        Solana RPC call. One cosign per row, and at most
  #        CdpRampTransaction::MAX_FAILED_SENDS failed landings per row.
  #   POST /cdp/offramp/send_status   — Phantom (web3): the confirmation poll.
  #        The server asks the chain; confirmed, failed and expired are
  #        terminal.
  #   POST /cdp/offramp/sent          — Phantom (web3): records the
  #        client-reported signature AFTER verifying it on-chain (never trust
  #        an unverified client signature — the Lazarus recover_pending_entry
  #        bug class), so the poll job/CDP settlement reconciles against it.
  class OfframpSendsController < BaseController
    # B4 / OPSEC-048: these endpoints move money — frozen accounts can't.
    before_action :require_unfrozen_account
    before_action :set_ramp

    # Managed mode. Idempotent-friendly: a row already in flight reports its
    # status instead of erroring, so a double-click converges.
    def confirm
      return render_mode_error("managed") unless @ramp.wallet_web2?
      if @ramp.sending? || @ramp.sent?
        return render json: { ok: true, status: @ramp.status }
      end
      return render_state_error unless @ramp.cdp_created?
      return render_deadline_error unless within_send_window?
      return render_minimum_error if below_minimum_withdrawal?

      rescue_and_log(target: @ramp, parent: current_user) do
        @ramp.update!(confirmed_at: Time.current)
        OfframpSendJob.perform_later(ramp_id: @ramp.id)
        render json: { ok: true, status: @ramp.reload.status }
      end
    rescue StandardError => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # Phantom mode: resolve the destination on-chain (gates every send) and
    # hand back the unsigned tx for Phantom to sign. The house is its fee
    # payer and has NOT signed it, so this wire cannot be sent by anyone until
    # #cosign judges it.
    #
    # A RETRY COMES THROUGH HERE TOO. After a send fails or expires the page
    # says "start the cash-out again" and calls this first. The row is still
    # :sending then (only #cosign rewinds it), and this action used to refuse
    # every :sending row, so the page answered 422 "isn't ready to send
    # (status: sending)" and the re-arm in #cosign could never be reached.
    #
    # A :sending row is prepared again ONLY when the chain says the recorded
    # send is dead (#retry_refusal). That read decides nothing: it rewinds and
    # counts nothing (its one possible write is a missing
    # last_valid_block_height, which only starts the count toward "dead"), and
    # #cosign reads the chain again and applies its own verdict under the row
    # lock (#rearm_verdict). It exists so a player is not asked to sign a
    # second transfer the server is about to refuse.
    def prepare
      return render_mode_error("Phantom") unless @ramp.wallet_web3?
      return render_state_error unless @ramp.cdp_created? || @ramp.sending?
      return render_deadline_error unless within_send_window?

      amount = amount_base_units
      if amount <= 0
        return render json: { error: "Cash-out amount isn't known yet — please retry in a moment." },
                      status: :unprocessable_entity
      end
      # Refuse the dust withdrawal HERE, with copy naming the floor, before the
      # builder's own unbypassable assertion turns it into a generic error.
      return render_minimum_error if below_minimum_withdrawal?

      rescue_and_log(target: @ramp, parent: current_user) do
        refusal = retry_refusal
        next render(json: refusal, status: :unprocessable_entity) if refusal

        destination = OfframpDestination.resolve(@ramp.to_address)
        built = Solana::Vault.new.build_user_usdc_transfer_unsigned(
          wallet_address: @ramp.wallet_address,
          destination_token_account: destination.token_account,
          amount_lamports: amount
        )
        # The prepare click is the explicit confirmation in Phantom mode (the
        # wallet popup is a second one) — stamp it for the same audit trail.
        @ramp.update!(confirmed_at: Time.current)
        render json: {
          serialized_tx: built[:serialized_tx],
          wallet_address: @ramp.wallet_address,
          destination_token_account: destination.token_account,
          amount_base_units: amount,
          cashout_deadline_at: @ramp.cashout_deadline_at&.iso8601
        }
      end
    rescue Solana::Vault::BelowMinimumWithdrawalError
      render_minimum_error
    rescue OfframpDestination::ResolutionError
      render json: { error: "Couldn't verify the Coinbase destination address — cash-out is paused for safety." },
             status: :unprocessable_entity
    rescue Solana::Client::RpcError
      render json: { error: "Solana is busy right now — please try again in a moment." },
             status: :bad_gateway
    rescue StandardError => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # Phantom mode: fill the house's fee-payer signature slot.
    #
    # Since phantom-cashout-needs-sol the cash-out wire names the ADMIN as fee
    # payer (Solana::Vault#build_user_usdc_transfer_unsigned), so Phantom's
    # signature alone does not make it broadcastable. Phantom signs first, this
    # endpoint validates, cosigns and simulates, and the client broadcasts the
    # result.
    #
    # The destination and amount are re-resolved HERE from the ramp row and are
    # never read off the request, so the guard measures the returned wire
    # against the server's own answer — the same source of truth #prepare used.
    def cosign
      return render_mode_error("Phantom") unless @ramp.wallet_web3?
      return render_state_error unless @ramp.cdp_created? || @ramp.sending?
      return render_deadline_error unless within_send_window?
      return render_minimum_error if below_minimum_withdrawal?

      signed_tx = params[:signed_tx].to_s
      if signed_tx.blank?
        return render json: { error: "signed_tx is required" }, status: :unprocessable_entity
      end

      amount = amount_base_units
      if amount <= 0
        return render json: { error: "Cash-out amount isn't known yet — please retry in a moment." },
                      status: :unprocessable_entity
      end

      rescue_and_log(target: @ramp, parent: current_user) do
        # NETWORK I/O FIRST, OUTSIDE THE LOCK. Both reads below are RPC, and a
        # row lock held across a network call ties up a database connection for
        # the length of somebody else's outage.
        destination = OfframpDestination.resolve(@ramp.to_address)
        probed_signature = @ramp.sending? ? @ramp.sent_signature.to_s : ""
        probed_status = probed_signature.present? ? recorded_send_status(probed_signature) : nil
        # THE VERDICT IS READ HERE TOO, because its proof is more RPC: the
        # finalized block height, then the status a second time
        # (OnchainSendVerdict#chain_send_verdict). The first hold below acts on
        # it only if the row still names the signature it was read for.
        # It comes back with the status it was judged on (the second read's,
        # when the first was absent), so nothing below reads a stale one.
        probed = probed_signature.present? ? recorded_send_judgment(probed_signature, probed_status) : nil
        # A ceiling on the block height the wire being cosigned can land in.
        # Its blockhash was fetched at #prepare, before this read. Nil when the
        # height cannot be read: the claim records none, the first verdict read
        # fills it in, and until then the send is never called dead.
        send_ceiling = OnchainSendVerdict.blockhash_ceiling(Solana::Config.client)

        vault = Solana::Vault.new
        outcome = nil
        signed = nil
        cosigned = nil

        # EVERYTHING THAT DECIDES OR MUTATES STATE RUNS UNDER THE ROW LOCK, in
        # two holds, because the pre-flight simulation between them is RPC. The
        # first decides whether this row may send at all, then guards and
        # cosigns; the second takes the claim. Without a lock two concurrent
        # requests both read :cdp_created and both walk away with a
        # broadcastable, house-funded wire for the SAME cash-out. Two requests
        # can still both reach a cosign here, but only one can claim, and only
        # the claimant's bytes are rendered. with_lock reloads, so every check
        # below sees fresh state. Only CPU work and UPDATEs happen inside either
        # hold — no RPC.
        @ramp.with_lock do
          if @ramp.sending? && @ramp.sent_signature.to_s != probed_signature
            # The row moved while we were on the network, so the verdict we
            # hold describes a DIFFERENT send. Refuse rather than rewind on a
            # stale probe.
            outcome = :in_flight
          else
            case rearm_verdict(probed, probed_signature)
            when :already_sent           then outcome = :already_sent
            when :in_flight              then outcome = :in_flight
            when :failed_sends_exhausted then outcome = :failed_sends_exhausted
            else
              # Audit C1 (admin blind-cosign): state what the SERVER means by
              # this cash-out — rebuilt from the ramp row's own wallet,
              # destination and amount — and let Solana::Cosign judge the
              # Phantom-signed wire against it. The admin is the fee payer here,
              # so an unguarded cosign would let a crafted wire spend the
              # admin's signature on something other than this cash-out.
              #
              # THE VERIFY IS NOW INSIDE THE COSIGN. #cosign_usdc_transfer takes
              # the expectation and refuses before it touches the admin key, so
              # "validate then cosign" is no longer a rule a caller can forget:
              # on reject this raises, the transaction rolls back, nothing is
              # signed and nothing is broadcastable.
              expectation = vault.usdc_transfer_expectation(
                wallet_address: @ramp.wallet_address,
                destination_token_account: destination.token_account,
                amount_lamports: amount
              )
              signed = vault.cosign_usdc_transfer(signed_tx, expectation: expectation)
            end
          end
        end

        # The hold above has COMMITTED, so the count it wrote is real. Written
        # here rather than inside the hold: a guard that refuses the wire rolls
        # the re-arm back, and a re-arm that did not happen must not be logged.
        log_failed_send_landing

        if signed
          # THE PRE-FLIGHT: simulate the house-signed bytes BEFORE the claim and
          # BEFORE they leave. The send below skips the node's own preflight,
          # so no node checks it after us, and a wire that
          # fails on chain still charges its fee payer — the house. On a failed
          # or unrunnable simulation this raises Vault::PreflightRejected: the
          # bytes are dropped, no claim was taken, and the row is exactly as the
          # first hold left it. Running it BEFORE the claim means a crash here
          # cannot leave a row claiming a signature that was never returned.
          vault.preflight_cosigned_wire!(signed[:signed_tx])

          @ramp.with_lock do
            # THE CAP IS THIS RETURN VALUE, AND IT HAS TO BE READ.
            # #mark_sending! answers false when the row is no longer claimable
            # (a concurrent request claimed it while we simulated), and a wire
            # rendered anyway is a wire that can be broadcast — which would make
            # the one-cosign-per-row cap decorative. Rendering is gated on the
            # claim SUCCEEDING.
            #
            # It also persists the signature BEFORE the signed bytes leave the
            # server: once the client holds a fully-signed wire the broadcast is
            # out of our hands, and a row that never learned the signature could
            # not be reconciled against the chain.
            if @ramp.mark_sending!(signed[:signature], last_valid_block_height: send_ceiling)
              cosigned = signed
              outcome = :ok
            else
              outcome = :claim_lost
            end
          end
        end

        case outcome
        when :ok
          # THE SERVER BROADCASTS, after the claim and never before it.
          #
          # The browser used to be handed these bytes and send them itself,
          # against the endpoint the layout gave every visitor. On mainnet that
          # endpoint answers 403 to a browser, so the cash-out was signed,
          # house-signed, claimed, and never sent. The keyed provider cannot go
          # to a browser, so the wire now leaves from here, through
          # Solana::Config.client, and the bytes are not returned at all.
          #
          # NOTHING NEW IS SIGNED. The cosign above is the same one; this is
          # the send that used to follow it in the page. skip_preflight because
          # #preflight_cosigned_wire! has just simulated these exact bytes, and
          # it matches what the page sent.
          #
          # THE ANSWER TO THE SEND IS NOT A VERDICT (Solana::SignedRelay). The
          # row is :sending with its signature and broadcast_at either way, so
          # #send_status and Cdp::OfframpRelayVerifyJob ask the chain, and a
          # retry goes back through #rearm_verdict, which rewinds on a
          # definitive answer only.
          broadcast = Solana::SignedRelay.new(client: vault.client)
                                         .broadcast(cosigned[:signed_tx], signature: cosigned[:signature], skip_preflight: true)
          Cdp::OfframpRelayVerifyJob.schedule(@ramp)
          render json: {
            ok: true,
            status: @ramp.status,
            state: "pending",
            broadcast: broadcast.state.to_s,
            tx_signature: cosigned[:signature],
            wallet_address: @ramp.wallet_address
          }
        when :already_sent
          render json: {
            error: "This cash-out was already sent. Give it a moment to confirm.",
            tx_signature: @ramp.sent_signature
          }, status: :unprocessable_entity
        when :in_flight
          render json: {
            error: "Your cash-out is still being confirmed on Solana. Give it a few minutes before trying again.",
            tx_signature: @ramp.sent_signature
          }, status: :unprocessable_entity
        when :failed_sends_exhausted
          render_failed_sends_exhausted_error
        else # :claim_lost
          render json: {
            error: "This cash-out is already being sent. Please refresh before trying again."
          }, status: :unprocessable_entity
        end
      end
    rescue Solana::Vault::UnsafeCosignError, Solana::Cosign::WireRejected => e
      # Both halves of the audit-C1 boundary: UnsafeCosignError when this server
      # could not state what it meant, WireRejected when the returned wire is not
      # it. The reason is logged HERE and returned NOWHERE — it names which check
      # tripped, which is an attacker's map.
      Rails.logger.warn(
        "[cosign][rejected] offramp_send:#{@ramp&.partner_user_ref} wallet=#{@ramp&.wallet_address} " \
        "reason=#{e.respond_to?(:reason) ? e.reason : e.class.name}: #{e.message}"
      )
      render json: { error: "That transaction didn't match your cash-out, so it wasn't signed. Please start the cash-out again." },
             status: :unprocessable_entity
    rescue Solana::Vault::PreflightUnavailable
      # MUST PRECEDE the Cosign::PreflightRejected rescue — it is a subclass of it. The
      # simulation gave no verdict (the RPC was unreachable or throttled, or
      # answered with nothing usable), so it says nothing about the wire or the
      # wallet, and the honest advice is to retry. Same copy and status as a
      # Solana::Client::RpcError below.
      render json: { error: "Solana is busy right now — please try again in a moment." },
             status: :bad_gateway
    rescue Solana::Cosign::PreflightRejected
      # The PROGRAM refused the simulated wire, so the player is pointed at the
      # one thing they can change. The program error and logs are in the
      # ErrorLog rescue_and_log wrote; the player gets only what they can act on.
      render json: { error: "Solana couldn't confirm this cash-out would go through, so it wasn't signed. " \
                            "Check that your wallet still holds the USDC, then start the cash-out again." },
             status: :unprocessable_entity
    rescue Solana::Vault::BelowMinimumWithdrawalError
      render_minimum_error
    rescue OfframpDestination::ResolutionError
      render json: { error: "Couldn't verify the Coinbase destination address — cash-out is paused for safety." },
             status: :unprocessable_entity
    rescue Solana::Client::RpcError
      render json: { error: "Solana is busy right now — please try again in a moment." },
             status: :bad_gateway
    rescue StandardError => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # Phantom mode: what became of the cash-out wire the server broadcast in
    # #cosign. The page polls this; it makes no Solana RPC call of its own.
    #
    #   confirmed  landed. Verified as this wallet's transfer and recorded
    #              (#mark_sent!), and the Coinbase status poll is nudged.
    #   failed     landed with an error, at confirmed or finalized. No USDC
    #              moved. The row is left as it is: the next #cosign counts
    #              the failure and re-arms it.
    #   expired    never landed, and the finalized block height is past its
    #              last valid height, so it no longer can. Same.
    #   pending    anything else: a status or an error seen only at
    #              `processed`, a block height that could not be read, and a
    #              status read that failed. The page keeps asking and is
    #              offered no retry.
    def send_status
      return render_mode_error("Phantom") unless @ramp.wallet_web3?
      if Solana::RelayThrottle.over?("offramp_status", @ramp.wallet_address, limit: 60)
        return render json: { error: "Too many requests. Please wait a minute." }, status: :too_many_requests
      end

      signature = @ramp.sent_signature.to_s
      return render json: send_state("confirmed", signature) if @ramp.sent? || @ramp.success?
      unless @ramp.sending? && signature.present?
        return render json: send_state(@ramp.failed? ? "failed" : "idle", signature)
      end

      relay = Solana::SignedRelay.new
      read, status = relay.read_status(signature)
      return render json: send_state("pending", signature) unless read

      case @ramp.chain_send_verdict(status, client: relay.chain_client) { relay.reread_status(signature) }
      when :landed
        # No semantic re-verification here, unlike #sent: this signature was
        # not reported by a client. #cosign derived it from the wire it had
        # just judged and house-signed, and stamped it before the send.
        rescue_and_log(target: @ramp, parent: current_user) do
          @ramp.mark_sent!(signature)
          OfframpPollJob.schedule_initial(@ramp)
        end
        render json: send_state("confirmed", signature)
      when :failed
        render json: send_state("failed", signature,
                                "The transfer failed on Solana, so no USDC was sent. Please start the cash-out again.")
      when :never_landed
        render json: send_state("expired", signature,
                                "The transfer was not sent in time, so no USDC was sent. Please start the cash-out again.")
      else
        render json: send_state("pending", signature)
      end
    rescue StandardError => e
      # Swallowed on purpose: the page keeps asking, and a failed read is not
      # a verdict. Logged so a read that never succeeds is not invisible.
      Rails.logger.warn("[cdp][send_status] #{@ramp&.partner_user_ref} answered pending after " \
                        "#{e.class}: #{Solana::Config.redact_message(e.message).to_s[0, 200]}")
      render json: send_state("pending", @ramp.sent_signature.to_s)
    end

    # Phantom mode: record the client-reported signature so the poll job can
    # reconcile. Verified on-chain first — found, no err, and signed by the
    # ramp's wallet.
    #
    # NO LONGER CALLED BY THIS APP'S PAGE: the server broadcasts in #cosign and
    # the page polls #send_status. Kept for a page loaded before that ship.
    def sent
      return render_mode_error("Phantom") unless @ramp.wallet_web3?

      signature = params[:tx_signature].to_s.strip
      if signature.blank?
        return render json: { error: "tx_signature is required" }, status: :unprocessable_entity
      end
      if @ramp.sent_signature.present? && @ramp.sent_signature != signature
        return render json: { error: "A different send is already recorded for this cash-out." },
                      status: :unprocessable_entity
      end

      rescue_and_log(target: @ramp, parent: current_user) do
        verify_reported_signature!(signature)
        unless @ramp.mark_sent!(signature)
          return render json: { error: "This cash-out can't accept a send in its current state (#{@ramp.status})." },
                        status: :unprocessable_entity
        end
        # Nudge reconciliation — idempotent, self-terminating loop (a second
        # schedule converges with any loop already running).
        OfframpPollJob.schedule_initial(@ramp)
        render json: { ok: true, status: @ramp.status, sent_signature: @ramp.sent_signature }
      end
    rescue SendVerificationError => e
      render json: { error: e.message }, status: :unprocessable_entity
    rescue StandardError => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    private

    class SendVerificationError < StandardError; end

    # Never raised. The ErrorLog record of a Phantom cash-out send that landed
    # and FAILED on chain, which the house paid the fee for — one per re-arm,
    # and one when the cap ends the row — so the bleed is visible in the error
    # log and Sentry rather than only in Rails.logger.
    class FailedSendLanded < StandardError; end

    # §10: refuse sends inside the last 3 minutes of the cashout window
    # (mirrors Cdp::OfframpSendJob::DEADLINE_SAFETY — the job re-checks).
    SEND_DEADLINE_SAFETY = 3.minutes

    def send_state(state, signature, message = nil)
      { ok: true, state: state, status: @ramp.status, tx_signature: signature.presence, message: message }.compact
    end

    def set_ramp
      @ramp = current_user.cdp_ramp_transactions.offramp
                          .find_by(partner_user_ref: params[:partner_user_ref])
      render json: { error: "not found" }, status: :not_found unless @ramp
    end

    def within_send_window?
      @ramp.cashout_deadline_at.present? &&
        Time.current <= @ramp.cashout_deadline_at - SEND_DEADLINE_SAFETY
    end

    def amount_base_units
      sell = @ramp.sell_amount
      return 0 if sell.nil?
      (sell * Cdp::OfframpSendJob::USDC_BASE_UNITS_PER_USDC).to_i
    end

    # The $0.99 withdrawal floor (Solana::Vault::MIN_WITHDRAWAL_BASE_UNITS). The
    # builders assert it too, so it cannot be skipped; this copy exists so a
    # person with $0.40 reads a floor rather than a fault.
    def below_minimum_withdrawal?
      amount = amount_base_units
      amount.positive? && amount < Solana::Vault::MIN_WITHDRAWAL_BASE_UNITS
    end

    def render_minimum_error
      render json: {
        error: "Minimum withdrawal is $#{Solana::Vault::MIN_WITHDRAWAL_USD}. " \
               "This cash-out is below that, so it can't be sent.",
        minimum_usd: Solana::Vault::MIN_WITHDRAWAL_USD
      }, status: :unprocessable_entity
    end

    # The history-searched status of a recorded send. `confirm_transaction` is
    # `getSignatureStatuses` with **searchTransactionHistory: true** — the whole
    # reason this is not `get_transaction`, which at `confirmed` commitment
    # answers nil for a transaction that is merely UNINDEXED and would make an
    # in-flight send read as a dead one.
    def recorded_send_status(signature)
      Solana::Config.client.confirm_transaction(signature)&.dig("value", 0)
    end

    # The verdict on a recorded send, given the status just read for it. One
    # call for #prepare and #cosign, so the two doors cannot read the chain two
    # ways. When the status is absent this reads the finalized block height and
    # then the status again (OnchainSendVerdict#judge_send); a failure of
    # either is :ambiguous. The answer carries the status it was judged on.
    def recorded_send_judgment(signature, status)
      @ramp.judge_send(status, client: Solana::Config.client) { recorded_send_status(signature) }
    end

    # May #prepare build another wire for this row? Nil when it may; otherwise
    # the refusal to render. It builds nothing and signs nothing; its one
    # write is a missing block-height ceiling for the recorded send.
    #
    # A row that is not :sending has no outstanding send. A :sending row has
    # one, and a second transfer is built only when the chain's verdict on the
    # first is DEFINITIVE, by the same CdpRampTransaction#send_verdict that
    # #rearm_verdict rewinds on:
    #
    #   :failed, :never_landed  the first can no longer move USDC: prepare.
    #                           #cosign counts and re-arms (#rearm_verdict).
    #   :landed                 the USDC already moved: refuse.
    #   :ambiguous              the first may still land: refuse. This is the
    #                           double send, and it is the common answer. An
    #                           error seen only at `processed` is here: it is
    #                           not final, and the transfer can still land.
    #
    # A read that raises is not a verdict: the caller's rescue answers "busy".
    def retry_refusal
      return nil unless @ramp.sending?

      signature = @ramp.sent_signature.to_s
      # #rearm_verdict proceeds for a claim with no signature; so does this.
      return nil if signature.blank?

      case recorded_send_judgment(signature, recorded_send_status(signature)).verdict
      when :failed, :never_landed
        nil
      when :landed
        { error: "This cash-out was already sent. Give it a moment to confirm.", tx_signature: signature }
      else
        { error: "Your cash-out is still being confirmed on Solana. Give it a few minutes before trying again.",
          tx_signature: signature }
      end
    end

    # ONE COSIGN PER CASH-OUT ROW, and the rewind that re-arms it.
    #
    # #cosign moves the row to :sending as soon as it returns a house-signed wire
    # that passed its simulation, so a row holds at most ONE outstanding wire —
    # every broadcast costs the house its fee whether the transfer succeeds or
    # fails. The simulation sees only failures present at cosign time; a wire
    # built to fail AFTER it (a Lighthouse clock assertion, or the USDC moved out
    # first) lands as :failed. Those re-arms are COUNTED, and the one that reaches
    # CdpRampTransaction::MAX_FAILED_SENDS ends the row :failed instead
    # (cap-cashout-failed-send-rearms). Only the throttle and the send window
    # bounded that loop before.
    #
    # The legitimate retry — the browser never managed to broadcast — is
    # re-armed here, and ONLY on a verdict that is DEFINITIVE. The verdict
    # itself is CdpRampTransaction#send_verdict, the same one
    # Cdp::OfframpSendJob#verify_pending_send rewinds on, because a wrong
    # rewind here has the identical consequence its #blockhash_lapsed? comment
    # names: a second full-amount transfer is built and the player's USDC is
    # sent TWICE.
    #
    # :ambiguous is the common case and it REFUSES. An absent status means
    # in-flight or not-yet-indexed just as often as it means never-broadcast,
    # and only the chain's block height tells them apart. An error seen at
    # `processed` is :ambiguous too: it can be dropped with its fork.
    #
    # `judged` was read by #cosign BEFORE the lock (#recorded_send_judgment)
    # for `signature`, which the row still names (the caller checked under the
    # lock). It carries the status it was judged on: the error logged below is
    # that status's, never the first read's, which is nil when the failure
    # showed only on the second read. Nothing is read here: no RPC under the
    # lock. Both rewinds are conditional on `signature` and are acted on only
    # when they won.
    def rearm_verdict(judged, signature)
      return :proceed unless @ramp.sending?
      return :proceed if @ramp.sent_signature.blank?

      case judged&.verdict
      when :landed
        :already_sent
      when :failed
        # Verified-dead AND house-paid: the wire executed, failed, and charged
        # its fee payer. Counted — see CdpRampTransaction#rearm_after_failed_send!.
        dead_signature = signature
        verdict = @ramp.rearm_after_failed_send!(signature)
        # Anything but the two recorded verdicts means the count was not
        # written, so refuse rather than cosign an uncounted attempt.
        return :in_flight unless %i[rearmed exhausted].include?(verdict)

        @failed_send_landing = { verdict: verdict, signature: dead_signature, err: judged.err,
                                 count: @ramp.failed_send_count }
        Rails.logger.warn("[cdp][cosign] #{@ramp.partner_user_ref} sig=#{dead_signature} failed on chain " \
                          "(failed send #{@ramp.failed_send_count} of #{CdpRampTransaction::MAX_FAILED_SENDS}) — " \
                          "#{verdict == :exhausted ? 'cap reached, row failed' : 're-arming for a fresh cosign'}")
        verdict == :exhausted ? :failed_sends_exhausted : :proceed
      when :never_landed
        # Verified-dead and never executed, so the house paid nothing: not
        # counted. reset_failed_send! clears the signature and its broadcast_at
        # anchor so a fresh, fully re-guarded attempt can be built.
        Rails.logger.warn("[cdp][cosign] #{@ramp.partner_user_ref} sig=#{signature} " \
                          "never landed — re-arming for a fresh cosign")
        @ramp.reset_failed_send!(signature) ? :proceed : :in_flight
      else
        :in_flight
      end
    end

    # The durable record of a failed landing, written once #cosign's first hold
    # has committed. Best-effort: the row's state is already decided, and a
    # failure to log must not turn a correct refusal or re-arm into a 422.
    def log_failed_send_landing
      landing = @failed_send_landing
      return unless landing

      outcome =
        if landing[:verdict] == :exhausted
          "cap reached — row failed, player told to start a new cash-out"
        else
          "re-armed for a fresh cosign"
        end
      error_log = ErrorLog.capture!(FailedSendLanded.new(
        "Cash-out #{@ramp.partner_user_ref}: house-paid send #{landing[:signature]} failed on chain " \
        "(err=#{landing[:err].inspect}) — failed send #{landing[:count]} of " \
        "#{CdpRampTransaction::MAX_FAILED_SENDS}; #{outcome}"
      ))
      error_log.target = @ramp
      error_log.target_name = @ramp.slug
      error_log.parent = current_user
      error_log.parent_name = current_user.slug if current_user.respond_to?(:slug)
      error_log.save!
    rescue StandardError => e
      Rails.logger.error("[cdp][cosign] #{@ramp.partner_user_ref} failed-send ErrorLog not written: " \
                         "#{e.class}: #{e.message}")
    end

    def render_mode_error(expected)
      render json: { error: "This cash-out isn't a #{expected}-wallet session." },
             status: :unprocessable_entity
    end

    def render_state_error
      return render_failed_sends_exhausted_error if @ramp.failed_sends_exhausted?

      render json: { error: "This cash-out isn't ready to send (status: #{@ramp.status})." },
             status: :unprocessable_entity
    end

    # Every counted send failed on chain, so no USDC left the wallet for this
    # cash-out. Coinbase's side of it lapses with the 30-minute window.
    def render_failed_sends_exhausted_error
      render json: { error: "This cash-out failed on Solana too many times, so we've closed it. " \
                            "No USDC was sent. Please start a new cash-out." },
             status: :unprocessable_entity
    end

    def render_deadline_error
      render json: { error: "The 30-minute send window for this cash-out has closed." },
             status: :unprocessable_entity
    end

    # Mirrors Solana::TxVerifier's posture (OPSEC-010) for a plain SPL
    # transfer: the tx must exist, have landed without error, and carry the
    # ramp's wallet in a SIGNER slot — an arbitrary successful signature
    # someone else produced can't be pinned to this cash-out.
    def verify_reported_signature!(signature)
      tx_info = Solana::Config.client.get_transaction(signature)
      raise SendVerificationError, "Transaction not found on-chain yet — wait for confirmation and retry." unless tx_info

      err = tx_info.dig("meta", "err")
      raise SendVerificationError, "Transaction failed on-chain (#{err.inspect})." if err

      message = tx_info.dig("transaction", "message")
      # Test stubs (config/initializers/test_solana_stubs.rb) return a
      # permissive { transaction: {} } shape for MockTxSignature… inputs —
      # same carve-out Solana::TxVerifier makes.
      return true if message.nil? && Rails.env.test?
      raise SendVerificationError, "Transaction missing message data." if message.nil?

      account_keys = message["accountKeys"] || []
      num_signers = message.dig("header", "numRequiredSignatures").to_i
      idx = account_keys.index(@ramp.wallet_address)
      unless idx && idx < num_signers
        raise SendVerificationError, "Transaction was not signed by this cash-out's wallet."
      end
      true
    end
  end
end

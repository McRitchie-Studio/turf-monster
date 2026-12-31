module Cdp
  # Settles a Phantom (web3) cash-out send that the server broadcast and whose
  # page never came back to ask (Cdp::OfframpSendsController#cosign, then a
  # closed tab).
  #
  # The managed path has always had this: Cdp::OfframpSendJob re-enqueues
  # itself until its signature confirms. The Phantom path did not need it while
  # the PAGE broadcast, because the page reported the signature itself. Now the
  # server broadcasts, so the server must learn the outcome without the page.
  #
  # READS ONLY. It holds no key, builds nothing and sends nothing.
  #
  #   landed     mark the row sent, nudge the Coinbase status poll.
  #   failed,    left exactly as they are. Only the user can sign a new
  #   expired    transfer, and the next cosign counts the failure and re-arms
  #              the row (OfframpSendsController#rearm_verdict).
  #   ambiguous  ask again shortly, until the send window plus a grace period.
  #              An error seen only at `processed` is here, and so is a send
  #              with no status while the block height cannot prove it dead.
  class OfframpRelayVerifyJob < ApplicationJob
    queue_as :default

    WAIT = 15.seconds
    GRACE = 10.minutes

    def self.schedule(ramp)
      set(wait: WAIT).perform_later(ramp_id: ramp.id)
    rescue StandardError => e
      # The broadcast has already happened. A queue fault must not turn a
      # sent cash-out into an error page; #send_status still settles it.
      Rails.logger.error("[cdp][relay] #{ramp.partner_user_ref} verify not scheduled: #{e.class}")
    end

    def perform(ramp_id:)
      ramp = CdpRampTransaction.find_by(id: ramp_id)
      return unless ramp&.offramp? && ramp.wallet_web3?
      return unless ramp.sending? && ramp.sent_signature.present?

      relay = Solana::SignedRelay.new
      signature = ramp.sent_signature
      read, status = relay.read_status(signature)
      verdict =
        if read
          ramp.chain_send_verdict(status, client: relay.chain_client) { relay.reread_status(signature) }
        else
          :ambiguous
        end

      case verdict
      when :landed
        # Recorded only on the row that still names the signature judged
        # (CdpRampTransaction#mark_sent! is conditional on it). A row that
        # moved on was settled by whoever moved it.
        if ramp.mark_sent!(signature)
          OfframpPollJob.schedule_initial(ramp)
          Rails.logger.info("[cdp][relay] #{ramp.partner_user_ref} confirmed on chain sig=#{signature}")
        end
      when :failed, :never_landed
        Rails.logger.warn("[cdp][relay] #{ramp.partner_user_ref} sig=#{signature} #{verdict}; awaiting the user's retry")
      else
        self.class.schedule(ramp) if window_open?(ramp)
      end
    end

    private

    def window_open?(ramp)
      deadline = ramp.cashout_deadline_at || (ramp.updated_at + 30.minutes)
      Time.current <= deadline + GRACE
    end
  end
end

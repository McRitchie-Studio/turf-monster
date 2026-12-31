module Admin
  # The two endpoints that put an operator's vault action on the chain and
  # read what became of it, for a controller whose page used to do both from
  # the browser (Admin::VaultStateController, Admin::VaultInitController).
  #
  #   POST <page>/relay         { relay_ticket, signed_tx }
  #   POST <page>/relay_status  { relay_ticket }
  #
  # Both answer `{ state, message, tx_signature, chain_error, detail }`, where
  # `state` is one of Solana::OperatorRelay::STATES. The page shows that state
  # to the operator as it is; there is no state here that means "wait and see".
  #
  # THE SERVER SIGNS NOTHING HERE. See Solana::OperatorRelay.
  #
  # Authorization is the including controller's own `require_admin`, the same
  # filter that guards its page, build and confirm actions. The ticket also
  # names the admin who built it, so one admin cannot relay another's build.
  #
  # The including controller defines RELAY_ACTIONS: the operator actions its
  # page serves. A ticket for any other action is refused.
  module OperatorRelayActions
    extend ActiveSupport::Concern

    RELAY_LIMIT = 10   # a minute, per admin. A brake pulled ten times a minute is not a brake.
    STATUS_LIMIT = 60  # a minute, per admin. The page reads every two seconds.

    # Wall-clock seconds (Solana::WallClock), beside the relay's own budget
    # (Solana::OperatorRelay::TOTAL_BUDGET). See the two methods that use them.
    BUILD_BUDGET = 8
    CEILING_BUDGET = 2

    # WHERE THE OPERATOR'S PAGE MAY CONNECT: this app, and the session
    # recorder. The app-wide policy says `connect-src 'self' https: wss:`,
    # which a page that sent its own transactions to an RPC provider needed.
    # These two pages make no such call now, so theirs names its hosts, and it
    # is ENFORCED in every environment (the app-wide policy is report-only
    # outside production), so e2e/admin_vault_server_broadcast.spec.js runs
    # the whole pause under it.
    #
    # What it buys: script injected into the page that holds the brake cannot
    # send what it reads to a host of its choosing, and a change that puts an
    # RPC call back in this page is blocked by the browser, in development.
    #
    # LogRocket's hosts are its published connect-src list
    # (docs.logrocket.com/docs/troubleshooting-sessions). The recorder loads only
    # in signed-in production. A host missing here costs a session replay of
    # this page; it cannot stop the pause, which talks only to 'self'.
    LOGROCKET_CONNECT_SOURCES = %w[
      https://*.logrocket.io https://*.lr-ingest.io https://*.logrocket.com https://*.lr-in.com
      https://*.lr-in-prod.com https://*.lr-ingest.com https://*.ingest-lr.com https://*.lr-intake.com
      https://*.intake-lr.com https://*.logr-ingest.com https://*.lrkt-in.com https://*.lgrckt-in.com
      https://*.logr-in.com
    ].freeze

    included do
      # Every action of the brake's two pages works with the cache store down
      # (lib/cache_failsafe.rb). Prepended, so the navbar reads that run as
      # before_actions are inside it, and so is the render of the layout.
      prepend_around_action :run_with_cache_failsafe

      content_security_policy(only: :show) do |policy|
        policy.connect_src :self, *LOGROCKET_CONNECT_SOURCES
      end
      content_security_policy_report_only false, only: :show
    end

    def relay
      return render_operator_relay_throttled if operator_relay_throttled?("operator_relay", RELAY_LIMIT)

      outcome = Solana::OperatorRelay.new.relay!(
        token: params[:relay_ticket], signed_wire: params[:signed_tx].to_s,
        admin_id: current_user.id, actions: self.class::RELAY_ACTIONS
      )
      Rails.logger.info("[operator-relay] admin=#{current_user.id} #{controller_name} state=#{outcome.state} sig=#{outcome.signature}")
      render json: outcome.as_json
    rescue Solana::OperatorRelay::Refused => e
      Rails.logger.warn("[operator-relay][refused] admin=#{current_user&.id} #{controller_name} reason=#{e.reason}")
      render json: { state: "not_sent", message: e.message }, status: :unprocessable_entity
    rescue StandardError => e
      # Raised somewhere between the ticket and the send, so this cannot say
      # which side of the send it fell on. The page is told exactly that, and
      # keeps reading the chain.
      log_operator_relay_error(e)
      render json: {
        state: "send_unclear",
        message: "SEND UNCLEAR. The server hit an error (#{e.class.name.demodulize}) while relaying, so the transaction " \
                 "may or may not have been sent. The status below is read from the chain."
      }, status: :internal_server_error
    end

    def relay_status
      return render_operator_status_throttled if operator_relay_throttled?("operator_relay_status", STATUS_LIMIT)

      outcome = Solana::OperatorRelay.new.status(
        token: params[:relay_ticket], admin_id: current_user.id, actions: self.class::RELAY_ACTIONS
      )
      render json: outcome.as_json
    rescue Solana::OperatorRelay::Refused => e
      Rails.logger.warn("[operator-relay][refused] admin=#{current_user&.id} #{controller_name} status reason=#{e.reason}")
      render json: { state: "status_unread", message: e.message }, status: :unprocessable_entity
    rescue StandardError => e
      log_operator_relay_error(e)
      render json: { state: "status_unread", message: Solana::OperatorRelay::MESSAGES[:status_unread] },
             status: :internal_server_error
    end

    private

    def run_with_cache_failsafe(&block)
      CacheFailsafe.during(&block)
    end

    # Seal the ticket for a wire a build action has just returned. `fee_payer`
    # is read here, where the builder has just used the server's key, so the
    # relay never loads one.
    # What #confirm must find on chain, from the build's own ticket: nil when
    # the request carries none (a page loaded before this shipped). With a
    # ticket, the signature the operator reports must be the one the BUILD
    # produced, and TxVerifier pins the instruction's whole data (the pause
    # reason; the init signers, threshold and treasury authority), so the
    # audit row cannot be written for some other transaction of the same name.
    def operator_relay_pin(action, tx_signature)
      return nil if params[:relay_ticket].blank?

      pin = Solana::OperatorRelay.new.confirmation_pin(token: params[:relay_ticket], admin_id: current_user.id,
                                                       actions: self.class::RELAY_ACTIONS)
      raise "This is not the #{action} this page built" unless pin[:action] == action.to_s
      raise "tx_signature is not the transaction this page built" unless pin[:signature] == tx_signature

      pin
    end

    def operator_relay_ticket(action, wire, facts)
      Solana::OperatorRelay.issue(
        action: action, wire: wire, admin_id: current_user.id,
        facts: facts.merge(fee_payer: Solana::Keypair.admin.to_base58),
        last_valid_block_height: operator_relay_ceiling
      )
    end

    # The ceiling on the block height this wire can land in, read after the
    # build. Never raises, and takes CEILING_BUDGET seconds at most: the wire
    # is built and the operator is waiting to sign it. nil means the status
    # read will never call this transaction NEVER LANDED.
    def operator_relay_ceiling
      Solana::WallClock.within(CEILING_BUDGET) { OnchainSendVerdict.blockhash_ceiling(Solana::Config.client) }
    rescue Solana::WallClock::Spent
      Rails.logger.warn("[operator-relay] block height unread inside #{CEILING_BUDGET}s, ticket sealed with no ceiling")
      nil
    end

    # The reads and the build of a pause or an unpause, for BUILD_BUDGET
    # seconds at most. A build needs a blockhash, so it cannot go on without
    # the RPC provider; what the bound buys is an answer the operator can act
    # on in seconds, where the same hang used to hold the page for minutes.
    # Nothing is signed by a wallet or sent before this returns.
    def within_operator_build_budget(&block)
      Solana::WallClock.within(BUILD_BUDGET, &block)
    rescue Solana::WallClock::Spent
      raise "The RPC provider did not answer in #{BUILD_BUDGET} seconds, so nothing was built and nothing was sent. " \
            "Try again now."
    end

    def operator_relay_throttled?(bucket, limit)
      Solana::RelayThrottle.over?(bucket, "admin-#{current_user.id}", limit: limit)
    end

    def render_operator_relay_throttled
      render json: { state: "not_sent", message: "Too many requests in one minute, so nothing was sent. Wait a minute and try again." },
             status: :too_many_requests
    end

    # A refused READ is no verdict on a wire that may be sent: never `not_sent`.
    def render_operator_status_throttled
      render json: { state: "status_unread", message: "STATUS UNREAD. Too many status reads in one minute, so this " \
                                                      "one was not made. This says nothing about the transaction." },
             status: :too_many_requests
    end

    def log_operator_relay_error(error)
      Rails.logger.error("[operator-relay] admin=#{current_user&.id} #{controller_name}##{action_name} " \
                         "#{error.class}: #{Solana::Config.redact_message(error.message).to_s[0, 300]}")
      create_error_log(error).save!
    rescue StandardError => e
      Rails.logger.error("[operator-relay] could not record a failure: #{e.class}")
    end
  end
end

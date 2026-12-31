module Solana
  # Puts an operator's vault action on the chain: `pause`, `unpause` and the
  # one-time `initialize`, from /admin/vault_state and /admin/vault_init.
  #
  # WHY THE SERVER. Those two pages built a web3.js Connection and sent the
  # signed wire from the operator's browser. On mainnet the only endpoint a
  # browser can be given answers 403 to any request with an `Origin` header,
  # so the emergency pause was signed and never sent. The browser now hands
  # the signed wire here, and it leaves through `Solana::Config.client`.
  #
  # THIS CLASS HOLDS NO KEY AND SIGNS NOTHING. Who signs is unchanged: the
  # builders in Solana::Vault sign the server's own slot when they build, as
  # they always did, and every other signature comes from the operator's
  # wallet. A wire with an empty or wrong slot is refused, never completed.
  #
  # THE TICKET. The build answers with a ticket: the wire this server built
  # and the facts it was built from, sealed with the app's secret
  # (ActiveSupport::MessageVerifier). The relay judges the returned wire
  # against the ticket, so a request cannot choose what it is judged against.
  # A ticket is a sealed copy of bytes the page already holds; it grants
  # nothing a wallet has not signed.
  #
  # No database row and no cache entry: the brake must not wait on either.
  # A wire sent twice is one transaction (the chain keys on its signature),
  # and #relay! asks the chain first, so a replay sends nothing.
  #
  #   #relay!  verify, ask the chain, simulate, send. Returns an Outcome.
  #   #status  what the chain says became of a ticket's transaction.
  class OperatorRelay
    ACTIONS = %w[pause unpause initialize].freeze

    VERIFIER = "operator_vault_relay".freeze
    # A ticket can be SENT for this long after its build. The blockhash it
    # anchors on dies sooner; this is the outer bound, not the window.
    RELAY_WINDOW = 5.minutes
    # A ticket can be ASKED ABOUT for this long, so the page can keep reading
    # the fate of a wire it has sent.
    STATUS_WINDOW = 30.minutes
    LAPSE = OnchainSendVerdict::BLOCKHASH_LAPSE

    # THE BRAKE'S TIME BUDGET, in wall-clock seconds (Solana::WallClock).
    #
    # Before these, each of the relay's three RPC calls could run for about 95
    # seconds against a provider that accepts a request and never answers, so
    # a pause could take nearly five minutes to tell the operator anything.
    # #relay! now answers within TOTAL_BUDGET, whatever the provider does.
    #
    # PRE_SEND_BUDGET is shared by the status read and the simulation. Both
    # are checks the send does not need: when the budget is spent they are
    # SKIPPED, not waited on, and the node's own preflight judges the wire. A
    # healthy provider answers each in well under half a second, so four
    # seconds is about ten times the pair, and it still fits the client's
    # first retry (a wait of 1 to 1.5 seconds) after a rate limit. A provider
    # that has not answered two reads in four seconds is not healthy, and the
    # brake stops asking it questions.
    #
    # SEND_BUDGET is the send's own. It is longer because the send is the
    # point: eight seconds fits the client's first two retries (waits of 1 to
    # 1.5 and 2 to 2.5 seconds) around a provider that answers slowly. Every
    # retry posts the same bytes; nothing here can build a second wire.
    #
    # The two come to twelve seconds, under half of the 30 seconds at which
    # the router cuts a request, so the page gets this server's own answer and
    # never the router's error page.
    #
    # STATUS_BUDGET bounds one status poll. The page reads every two seconds;
    # a read cut off here answers STATUS UNREAD and the next poll asks again.
    PRE_SEND_BUDGET = 4
    SEND_BUDGET = 8
    TOTAL_BUDGET = PRE_SEND_BUDGET + SEND_BUDGET
    STATUS_BUDGET = 4

    # What the operator is told. Every state is a statement of fact:
    #
    #   not_sent          nothing left this server
    #   sent_unconfirmed  the node took the wire; the chain has no FINAL verdict
    #                     yet. An error seen only at `processed` is here, with
    #                     the error shown: "failed (not final)"
    #   send_unclear      the send got no clean answer; the wire MAY be on its
    #                     way (Solana::SignedRelay::Broadcast)
    #   confirmed         landed without an error, at confirmed or finalized
    #   failed            landed WITH an error, at confirmed or finalized;
    #                     `err` is the chain's own
    #   expired           never landed, and the finalized block height is past
    #                     its last valid height, so it no longer can
    #   status_unread     the status read failed; this says nothing about the
    #                     transaction
    STATES = %w[not_sent sent_unconfirmed send_unclear confirmed failed expired status_unread].freeze

    Outcome = Struct.new(:state, :signature, :message, :err, :detail, keyword_init: true) do
      def as_json(*)
        { state: state.to_s, tx_signature: signature, message: message, chain_error: err, detail: detail }.compact
      end
    end

    # The request is not a transaction this server built for this operator.
    # #reason is for SERVER LOGS; #message is safe to show.
    class Refused < StandardError
      attr_reader :reason

      def initialize(reason, message)
        @reason = reason.to_s
        super(message)
      end
    end

    MESSAGES = {
      mismatch: "That transaction is not the one this server built, so it was NOT SENT. Build it again.",
      stale: "That build is too old to send, so it was NOT SENT. Build it again and sign promptly.",
      ticket: "That build could not be read, so nothing was sent. Build it again.",
      not_sent_program: "NOT SENT. The program refused this transaction in simulation.",
      sent_unconfirmed: "SENT, UNCONFIRMED. The node accepted the transaction; the chain has not confirmed it yet.",
      send_unclear: "SEND UNCLEAR. The node did not give a clean answer, so the transaction may or may not be on its way. " \
                    "The status below is read from the chain.",
      send_expired: "SEND UNCLEAR. The node says the blockhash is too old, so the transaction was most likely not sent. " \
                    "The status below is read from the chain.",
      send_no_answer: "SEND UNCLEAR. The node did not answer the send within #{SEND_BUDGET} seconds, so the transaction " \
                      "may or may not be on its way. The status below is read from the chain.",
      checks_skipped: "The RPC provider did not answer in time, so the %<checks>s skipped and the node's own check judged it.",
      confirmed: "CONFIRMED on chain.",
      failed: "FAILED on chain. The transaction landed and the program returned an error.",
      failed_not_final: "FAILED (NOT FINAL). The chain shows an error for this transaction, but not at a confirmed block yet. " \
                        "It is not a final answer: the transaction may still land.",
      expired: "NEVER LANDED. The chain is past this transaction's last valid block height, so it can no longer land.",
      pending: "UNCONFIRMED. The chain has not confirmed this transaction yet.",
      status_unread: "STATUS UNREAD. The RPC provider did not answer, so this says nothing about the transaction."
    }.freeze

    # Seal a ticket for a wire a builder has just returned.
    #
    # `facts` are what the wire was built FROM, and #relay! derives the
    # expected instruction from them, not from the wire:
    #
    #   pause       fee_payer, cosigner, reason
    #   unpause     fee_payer, cosigner, extras
    #   initialize  fee_payer, creator, signers, threshold, treasury_authority
    #
    # `fee_payer` is the address of the key that signed the build. It is
    # recorded here, where the builder has just used that key, so that the
    # relay never has to load one to learn its address.
    #
    # `last_valid_block_height` is a ceiling on the block height the wire can
    # land in (OnchainSendVerdict.blockhash_ceiling, read by the caller after
    # the build), or nil. #status calls a transaction NEVER LANDED only when
    # the finalized height is past it; a ticket with none never reads expired.
    def self.issue(action:, wire:, admin_id:, facts:, now: Time.current, last_valid_block_height: nil)
      raise ArgumentError, "unknown operator action #{action.inspect}" unless ACTIONS.include?(action.to_s)
      signature =
        begin
          SignedRelay.built_signature(wire)
        rescue WireMessage::MalformedError
          nil
        end
      raise ArgumentError, "the built wire does not carry its fee payer's signature" if signature.blank?

      verifier.generate(
        { "action" => action.to_s, "wire" => wire, "admin_id" => admin_id, "facts" => facts.deep_stringify_keys,
          "built_at" => now.to_f, "last_valid_block_height" => last_valid_block_height }.compact,
        expires_in: STATUS_WINDOW
      )
    end

    def self.verifier
      Rails.application.message_verifier(VERIFIER)
    end

    # The budgets are arguments so a test can run a hung provider in a fraction
    # of a second. Production passes none.
    def initialize(client: nil, relay: nil, vault: nil, pre_send_budget: PRE_SEND_BUDGET, send_budget: SEND_BUDGET,
                   status_budget: STATUS_BUDGET)
      @client = client
      @relay = relay
      @vault = vault
      @pre_send_budget = pre_send_budget
      @send_budget = send_budget
      @status_budget = status_budget
    end

    # The operator's wallet returned signed bytes. Returns an Outcome; raises
    # Refused when the request is not a wire this server built for this
    # operator and this endpoint (`actions`).
    #
    # In order:
    #
    #   1. The ticket opens, is this operator's, names an action this endpoint
    #      serves, and is young enough to send.
    #   2. Solana::SignedRelay#verify!: the wire is the built wire (fee payer,
    #      exact signer set, instructions, pinned blockhash), it holds exactly
    #      one instruction of the app's program with the expected data and the
    #      expected leading accounts, every signature slot verifies, and its
    #      signature is the one the build produced.
    #   3. The chain is asked about that signature. If it already has a
    #      verdict, that verdict is the answer and nothing is sent (a replay).
    #   4. Simulate. A program refusal means NOT SENT, with the program's
    #      error. A simulation that could not RUN does not stop the send: the
    #      node's own preflight still judges the wire, and a brake that waits
    #      on a second healthy RPC call is a weaker brake.
    #   5. Send, with the node's preflight on.
    def relay!(token:, signed_wire:, admin_id:, actions: ACTIONS)
      ticket = open_ticket(token, admin_id: admin_id, actions: actions)
      if Time.current.to_f > ticket.fetch("built_at") + RELAY_WINDOW
        raise Refused.new(:ticket_stale, MESSAGES[:stale])
      end

      message =
        begin
          relay.verify!(signed_wire, built_wire: ticket.fetch("wire"), signers: expected_signers(ticket),
                                     instruction: instruction_pin(ticket), encoding: :base64)
        rescue SignedRelay::Refused => e
          raise Refused.new(e.reason, MESSAGES[:mismatch])
        end
      signature = message.signature

      # Steps 3 and 4 share one deadline (PRE_SEND_BUDGET). A step the deadline
      # cuts off, or finds already passed, is skipped and named to the operator.
      wire = message.to_base64
      pre_send = WallClock.clock + @pre_send_budget
      skipped = []

      begin
        known = WallClock.before(pre_send) do
          read, chain = relay.read_status(signature)
          chain_outcome(chain, signature, ticket) if read && chain
        end
        return known if known
      rescue WallClock::Spent
        skipped << "status read"
      end

      begin
        WallClock.before(pre_send) { relay.simulate!(wire) }
      rescue SignedRelay::SimulationRefused => e
        return Outcome.new(state: :not_sent, signature: signature, message: MESSAGES[:not_sent_program],
                           err: e.err, detail: ErrorDetail.for(e.err))
      rescue SignedRelay::SimulationUnavailable => e
        Rails.logger.warn("[operator-relay] #{ticket['action']} #{signature} simulation unavailable, sending under the " \
                          "node's preflight: #{e.message.to_s[0, 200]}")
      rescue WallClock::Spent
        skipped << "simulation"
      end
      if skipped.any?
        Rails.logger.warn("[operator-relay] #{ticket['action']} #{signature} skipped #{skipped.join(' and ')}: " \
                          "no answer inside #{@pre_send_budget}s, sending under the node's preflight")
      end

      # Step 5, under its own budget. ONE wire: these are the bytes the wallet
      # returned, and nothing on this path can build others. A send the budget
      # cuts off may have left, so it is SEND UNCLEAR and never NOT SENT.
      sent =
        begin
          WallClock.within(@send_budget) { relay.broadcast(wire, signature: signature) }
        rescue WallClock::Spent
          Rails.logger.warn("[operator-relay] #{ticket['action']} #{signature} send got no answer inside #{@send_budget}s")
          nil
        end
      state, text =
        case sent&.state
        when :sent, :already_processed then [:sent_unconfirmed, MESSAGES[:sent_unconfirmed]]
        when :expired then [:send_unclear, MESSAGES[:send_expired]]
        when nil then [:send_unclear, MESSAGES[:send_no_answer]]
        else [:send_unclear, MESSAGES[:send_unclear]]
        end
      Outcome.new(state: state, signature: signature, message: [text, skipped_note(skipped)].compact.join(" "))
    end

    # What the chain says became of a ticket's transaction. Reads only, and
    # for STATUS_BUDGET seconds at most: a read cut off is STATUS UNREAD.
    def status(token:, admin_id:, actions: ACTIONS)
      ticket = open_ticket(token, admin_id: admin_id, actions: actions)
      signature = SignedRelay.built_signature(ticket.fetch("wire"))
      unread = Outcome.new(state: :status_unread, signature: signature, message: MESSAGES[:status_unread])

      WallClock.within(@status_budget) do
        read, chain = relay.read_status(signature)
        read ? chain_outcome(chain, signature, ticket) : unread
      end
    rescue WallClock::Spent
      unread
    end

    # The facts of an opened ticket, for a caller that must act on them (the
    # confirm step reads who was meant to sign). Raises Refused.
    def facts(token:, admin_id:, actions: ACTIONS)
      ticket = open_ticket(token, admin_id: admin_id, actions: actions)
      ticket.fetch("facts").merge("action" => ticket.fetch("action"))
    end

    # What the confirm step must find on chain for a ticket's transaction: the
    # signature the build produced (so the message is the built one, whole)
    # and the instruction's full data, with the facts it was built from.
    # Raises Refused.
    def confirmation_pin(token:, admin_id:, actions: ACTIONS)
      ticket = open_ticket(token, admin_id: admin_id, actions: actions)
      action = ticket.fetch("action")
      { action: action, signature: SignedRelay.built_signature(ticket.fetch("wire")),
        instruction_data: self.class.instruction_data(action, ticket.fetch("facts")), facts: ticket.fetch("facts") }
    end

    # The instruction data each action must carry, from the ticket's facts.
    # Written out here, apart from the builders in Solana::Vault, on purpose:
    # the relay states what it expects without asking the code it is judging.
    # test/services/solana/operator_relay_test.rb holds the two equal.
    def self.instruction_data(action, facts)
      case action.to_s
      when "pause"
        reason = facts.fetch("reason").to_s.b.bytes.first(64)
        Transaction.anchor_discriminator("pause") + (reason + [0] * (64 - reason.length)).pack("C*")
      when "unpause"
        Transaction.anchor_discriminator("unpause")
      when "initialize"
        Transaction.anchor_discriminator("initialize") +
          facts.fetch("signers").map { |key| Borsh.encode_pubkey(Keypair.decode_base58(key)) }.join +
          Borsh.encode_u8(Integer(facts.fetch("threshold"))) +
          Borsh.encode_pubkey(Keypair.decode_base58(facts.fetch("treasury_authority")))
      else
        raise ArgumentError, "unknown operator action #{action.inspect}"
      end
    end

    # The chain's error, with the program's own name for it where the pinned
    # IDL (Solana::Config::IDL_PATH) has one. Never raises.
    module ErrorDetail
      def self.for(err)
        return nil if err.nil?

        code = custom_code(err)
        return err.to_json if code.nil?

        named = names[code]
        named ? "#{named[:name]}: #{named[:msg]} (program error #{code})" : "program error #{code}"
      rescue StandardError
        err.to_s
      end

      def self.custom_code(err)
        return nil unless err.is_a?(Hash)

        inner = Array(err["InstructionError"]).last
        inner.is_a?(Hash) ? inner["Custom"] : nil
      end

      def self.names
        @names ||= Array(JSON.parse(File.read(Config::IDL_PATH))["errors"]).to_h do |row|
          [row["code"], { name: row["name"], msg: row["msg"] }]
        end
      end
    end

    private

    def client
      @client ||= Config.client
    end

    def relay
      @relay ||= SignedRelay.new(client: client)
    end

    def vault
      @vault ||= Vault.new(client: client)
    end

    # One sentence naming the pre-send checks that were skipped, or nil.
    def skipped_note(skipped)
      return nil if skipped.empty?

      checks = skipped.size == 1 ? "#{skipped.first} was" : "#{skipped.join(' and the ')} were"
      format(MESSAGES[:checks_skipped], checks: checks)
    end

    def open_ticket(token, admin_id:, actions:)
      ticket =
        begin
          self.class.verifier.verify(token.to_s)
        rescue ActiveSupport::MessageVerifier::InvalidSignature
          raise Refused.new(:ticket_invalid, MESSAGES[:ticket])
        end
      unless ticket.is_a?(Hash) && ticket["wire"].present? && ticket["facts"].is_a?(Hash) && ticket["built_at"].is_a?(Numeric)
        raise Refused.new(:ticket_invalid, MESSAGES[:ticket])
      end
      raise Refused.new(:ticket_not_this_operator, MESSAGES[:ticket]) unless admin_id.present? && ticket["admin_id"] == admin_id
      unless ACTIONS.include?(ticket["action"]) && Array(actions).map(&:to_s).include?(ticket["action"])
        raise Refused.new(:ticket_wrong_action, MESSAGES[:ticket])
      end

      ticket
    end

    # The wallets that must sign beside the fee payer.
    def expected_signers(ticket)
      facts = ticket.fetch("facts")
      case ticket.fetch("action")
      when "initialize" then [facts.fetch("creator")]
      when "unpause" then [facts.fetch("cosigner"), *Array(facts["extras"])]
      else [facts.fetch("cosigner")]
      end
    end

    # What the one instruction must be: the app's program, the exact call,
    # and the accounts that name who is acting and on what. For pause and
    # unpause those are the server's vault signer (the fee payer that signed
    # the build), the operator's cosigner, and the VaultState account; for
    # initialize, the creator and the VaultState account.
    def instruction_pin(ticket)
      facts = ticket.fetch("facts")
      vault_state = vault.vault_state_pda.first
      leading =
        if ticket.fetch("action") == "initialize"
          [facts.fetch("creator"), vault_state]
        else
          [facts.fetch("fee_payer"), facts.fetch("cosigner"), vault_state]
        end
      { program_id: Config::PROGRAM_ID, data: self.class.instruction_data(ticket.fetch("action"), facts),
        leading_accounts: leading }
    rescue KeyError, ArgumentError, TypeError => e
      raise Refused.new(:ticket_facts, "#{MESSAGES[:ticket]} (#{e.class})")
    end

    # A ticket judged by the one verdict every send reads (OnchainSendVerdict).
    # It holds no row: the floor is measured from the build, and the ceiling
    # is the one sealed into the ticket, so nothing is recorded here.
    TicketSend = Struct.new(:ticket) do
      include OnchainSendVerdict

      def broadcast_at = Time.zone.at(ticket.fetch("built_at"))
      def send_last_valid_block_height = ticket["last_valid_block_height"]
      def send_ceiling_recordable? = false
    end

    # DISPLAY ONLY: nothing is rewound or rebuilt on this answer. It still
    # says only what is final. An error seen at `processed` can be dropped
    # with its fork, so it is shown as unconfirmed, with the error, until the
    # chain confirms it. NEVER LANDED needs the finalized block height past
    # the ticket's ceiling; with no readable height it stays unconfirmed.
    def chain_outcome(chain, signature, ticket)
      # The error shown is the JUDGED status's (OnchainSendVerdict::Judgment):
      # when the first read was absent the verdict comes from the second, and
      # `chain` is then nil.
      judged = TicketSend.new(ticket).judge_send(chain, client: client) { relay.reread_status(signature) }
      err = judged.err
      case judged.verdict
      when :landed
        Outcome.new(state: :confirmed, signature: signature, message: MESSAGES[:confirmed])
      when :failed
        Rails.logger.warn("[operator-relay] #{ticket['action']} #{signature} failed on chain err=#{err.inspect.to_s[0, 200]}")
        Outcome.new(state: :failed, signature: signature, message: MESSAGES[:failed], err: err,
                    detail: ErrorDetail.for(err))
      when :never_landed
        Outcome.new(state: :expired, signature: signature, message: MESSAGES[:expired])
      else
        if err
          Outcome.new(state: :sent_unconfirmed, signature: signature, message: MESSAGES[:failed_not_final],
                      err: err, detail: ErrorDetail.for(err))
        else
          Outcome.new(state: :sent_unconfirmed, signature: signature, message: MESSAGES[:pending])
        end
      end
    end
  end
end

module Solana
  # Puts a wire that is ALREADY fully signed on the chain, for the browser.
  #
  # WHY THE SERVER. A wallet page used to call the cluster itself: the layout
  # handed it `data-solana-rpc-url`, and on mainnet that was the public
  # endpoint, which answers 403 to any request that carries an `Origin`
  # header. So a rename or a Phantom cash-out was signed and then never sent.
  # The keyed provider cannot go to a browser, so the browser hands the signed
  # wire to the server and the server sends it through `Solana::Config.client`.
  #
  # THIS CLASS HOLDS NO KEY AND SIGNS NOTHING. It reads public keys off wires
  # and checks signatures. A wire with an empty or wrong signature slot is
  # refused; it is never completed here.
  #
  # Three steps, so a caller can put its own claim between them:
  #
  #   #verify!    judge the returned wire against the wire this server built
  #   #simulate!  ask the program for its verdict; provably nothing was sent
  #   #broadcast  send; never raises, and never claims more than it knows
  #
  # and #read_status for the confirmation poll.
  class SignedRelay
    # The returned wire is not the transaction this server built for this
    # user. #reason is a short code for SERVER LOGS ONLY: echoed to a client,
    # it tells an attacker which check tripped.
    class Refused < StandardError
      attr_reader :reason

      def initialize(reason, detail = nil)
        @reason = reason.to_s
        super(detail ? "#{@reason}: #{detail}" : @reason)
      end
    end

    # The simulation refused the wire, or could not be run. Nothing was sent.
    class SimulationRefused < StandardError
      attr_reader :err

      def initialize(message, err: nil)
        @err = err
        super(message)
      end
    end
    class SimulationUnavailable < StandardError; end

    # What a send is known to have done.
    #
    #   :sent               the node took the wire
    #   :already_processed  the node says this signature is already on chain
    #   :expired            the node says the blockhash is too old
    #   :uncertain          anything else: the wire MAY be on its way
    #
    # None of these is a verdict on the transaction. `Solana::Client#call`
    # re-posts a wire after a read timeout and returns only the last answer,
    # so no answer from a send proves the wire was not forwarded. The caller
    # keeps its claim and asks the chain (#read_status).
    Broadcast = Struct.new(:state, :signature, keyword_init: true) do
      def accepted?
        %i[sent already_processed].include?(state)
      end
    end

    # The most seconds one relay call may spend waiting between RPC retries.
    # A person is waiting on a wire whose blockhash is ageing.
    WAIT_BUDGET = 5

    def initialize(client: nil)
      @client = client
    end

    # Judge `signed_wire` (what the wallet returned) against `built_wire`
    # (what THIS SERVER built and kept in its own storage, never a request
    # parameter). Returns the decoded Solana::WireMessage, or raises Refused.
    #
    # The checks, in order:
    #
    #   1. The wire parses as a legacy transaction. A versioned (v0) message
    #      is refused: its address-table accounts cannot be read here.
    #   2. `Cosign::Expectation` (the same judge the cosign path uses): account
    #      0 is the built wire's fee payer and writable; the signer set is
    #      exactly that fee payer plus `signer` (or every key in `signers`,
    #      for an operator action that takes more than one wallet:
    #      Solana::OperatorRelay); the instructions equal the
    #      built ones (program, ordered accounts, data, order); ComputeBudget
    #      is read and capped; Lighthouse may add assertions only; the recent
    #      blockhash is the one built on.
    #   3. `instruction` pins the flow, from facts the server holds about the
    #      signed-in user and not from either wire: exactly one instruction
    #      remains, on `program_id`, with exactly `data`, and its first
    #      accounts are `leading_accounts` (the accounts that must belong to
    #      this user).
    #   4. EVERY signature slot holds a valid signature over these bytes. This
    #      class cannot fill a slot, so an empty one is a refusal.
    #   5. The transaction's signature is the one the built wire named, when
    #      the built wire already carried its fee payer's signature.
    def verify!(signed_wire, built_wire:, instruction:, signer: nil, signers: nil, encoding: :base64)
      built = parse!(built_wire, :base64, :unusable_built_wire)
      message = parse!(signed_wire, encoding, :unparseable_wire)
      named = [signer, *Array(signers)].compact
      raise ArgumentError, "name the wallet or wallets that must sign" if named.empty?

      signer_bytes = named.map { |key| Cosign.key_bytes(key) }

      expectation =
        begin
          Cosign::Expectation.from_wire(built_wire, fee_payer: built.fee_payer, pin_blockhash: true)
        rescue ArgumentError => e
          raise Refused.new(:unusable_built_wire, e.message)
        end
      # A set, not a sequence: the built wire orders its signer slots by its
      # own account layout, and the caller names who, not where.
      unless signer_bytes.uniq.size == signer_bytes.size && expectation.cosigners.sort == signer_bytes.sort
        raise Refused.new(:built_wire_signer_mismatch, "the built wire's cosigners are not exactly the named wallets")
      end

      begin
        expectation.verify!(message)
      rescue Cosign::WireRejected => e
        raise Refused.new(e.reason, e.message)
      end

      pin_instruction!(message, instruction)

      message.num_required_signatures.times do |slot|
        raise Refused.new(:signature_missing, "slot #{slot} is unsigned") if message.signature_slot_empty?(slot)
        raise Refused.new(:signature_invalid, "slot #{slot} does not verify") unless message.signature_valid?(slot)
      end

      if !built.signature_slot_empty?(0) && built.signature != message.signature
        raise Refused.new(:signature_mismatch, "the returned wire is not the transaction that was built")
      end

      message
    end

    # The signature a built wire will carry on chain, or nil when its fee
    # payer has not signed yet. Pure: no RPC.
    def self.built_signature(built_wire_base64)
      message = WireMessage.parse_base64(built_wire_base64)
      message.signature_slot_empty?(0) ? nil : message.signature
    end

    # The program's verdict, before anything is sent. `sig_verify: false`
    # because #verify! checked every signature; `replace_recent_blockhash`
    # because the send judges the blockhash and this judges the program.
    def simulate!(wire_base64)
      result =
        begin
          with_budget { client.simulate_transaction(wire_base64, sig_verify: false, replace_recent_blockhash: true) }
        rescue StandardError => e
          raise SimulationUnavailable, Config.redact_message("#{e.class}: #{e.message}")
        end
      raise SimulationUnavailable, "the simulation gave no verdict" unless result.is_a?(Hash)
      return true if result["err"].nil?

      raise SimulationRefused.new("simulation failed: #{result['err'].inspect}", err: result["err"])
    end

    # Send. Never raises. The provider's error text can carry its URL, so it is
    # redacted before it is logged, and it is never returned.
    def broadcast(wire_base64, signature:, skip_preflight: false, preflight_commitment: nil)
      returned = with_budget do
        client.send_transaction(wire_base64, skip_preflight: skip_preflight, preflight_commitment: preflight_commitment)
      end
      if returned.present? && returned != signature
        Rails.logger.error("[relay] node answered #{returned} for #{signature}")
        return Broadcast.new(state: :uncertain, signature: signature)
      end

      Broadcast.new(state: :sent, signature: signature)
    rescue StandardError => e
      message = Config.redact_message("#{e.class}: #{e.message}")
      state =
        if message.match?(/already been processed|AlreadyProcessed/i) then :already_processed
        elsif message.match?(/blockhash not found/i) then :expired
        else :uncertain
        end
      Rails.logger.warn("[relay] send #{signature} -> #{state}: #{message.to_s[0, 300]}")
      Broadcast.new(state: state, signature: signature)
    end

    # [read?, status]. `status` is the history-searched getSignatureStatuses
    # row, or nil when the cluster has none. `read?` is false when the read
    # FAILED: that is no answer at all, and a caller must not take it for
    # "absent", which after the blockhash window means "never landed".
    def read_status(signature)
      result = with_budget { client.confirm_transaction(signature) }
      [true, result&.dig("value", 0)]
    rescue StandardError => e
      Rails.logger.warn("[relay] status #{signature} unread: #{Config.redact_message("#{e.class}: #{e.message}").to_s[0, 200]}")
      [false, nil]
    end

    # The second status read a verdict makes after it has read the proof that
    # a wire is dead (OnchainSendVerdict#chain_send_verdict). The value, or a
    # raise when the read failed: an unread status must end that verdict
    # :ambiguous, never "absent".
    def reread_status(signature)
      read, status = read_status(signature)
      raise OnchainSendVerdict::Unread, "status unread" unless read

      status
    end

    # The client the reads above go through, for a caller that must read the
    # block height from the same provider.
    def chain_client
      client
    end

    private

    def client
      @client ||= Config.client
    end

    def with_budget(&block)
      Solana::Client.with_wait_budget(WAIT_BUDGET, &block)
    end

    def parse!(wire, encoding, reason)
      WireMessage.parse_encoded(wire.to_s, encoding)
    rescue WireMessage::MalformedError, ArgumentError => e
      raise Refused.new(reason, e.message)
    end

    def pin_instruction!(message, instruction)
      program_id = Cosign.key_bytes(instruction.fetch(:program_id))
      own = message.instructions.reject do |ix|
        ix[:program_id] == ComputeBudget::PROGRAM_ID.b || ix[:program_id] == Cosign::LIGHTHOUSE_PROGRAM_ID.b
      end
      raise Refused.new(:instruction_count, "#{own.size} instructions where one was expected") unless own.size == 1

      ix = own.first
      raise Refused.new(:wrong_program, "the instruction is not on the expected program") unless ix[:program_id] == program_id
      raise Refused.new(:wrong_instruction, "the instruction data is not the expected call") unless ix[:data] == instruction.fetch(:data).b

      leading = Array(instruction[:leading_accounts]).map { |key| Cosign.key_bytes(key) }
      unless ix[:accounts].first(leading.size) == leading
        raise Refused.new(:wrong_accounts, "the instruction does not name this user's accounts")
      end
    end
  end
end

module Usernames
  # A self-custody (Phantom, Solflare, Backpack, exported) username rename,
  # from the wire the server builds to the name in the database.
  #
  # THE BROWSER MAKES NO SOLANA RPC CALL. It used to broadcast the signed
  # wire and poll for confirmation itself, against the endpoint the layout
  # handed it. On mainnet that endpoint answers 403 to a browser, so a rename
  # was signed and never sent, or was sent by the wallet and never finalized.
  # Now the browser hands the signed wire to the server (#relay!), asks the
  # server what became of it (#status), and the server writes the name
  # (#finalize!).
  #
  # THE ROW. Each rename is one PendingTransaction, `tx_type: "set_username"`,
  # target the user. It is the model that already is "a wire this server built
  # and must learn the fate of": it carries the claim, the signature, the
  # broadcast time and the four-way verdict (OnchainSendVerdict).
  #
  #   pending    built; the wallet has not answered, or answered elsewhere
  #   submitted  claimed: the wire went out, or the wallet says it sent it
  #   confirmed  landed, verified, and the name is in the database
  #   failed     landed with an error, or was refused before it was sent
  #   expired    never landed and its blockhash can no longer land
  #
  # THE SIGNATURE IS KNOWN AT BUILD TIME. `Vault#build_set_username` signs the
  # fee payer's slot when it builds, and a transaction's id is that first
  # signature. So the row names its transaction before any wallet sees it, and
  # a rename can be found on chain even when the browser never reports back:
  # the wallet broadcast it and the tab closed. #sweep finds those.
  #
  # NOTHING HERE SIGNS. No key is loaded. The seed bonus for a first rename is
  # a server-signed grant, and it stays where it was: in the request the user
  # makes (AccountsController#confirm_username), never in the sweep.
  class Rename
    TX_TYPE = "set_username".freeze
    OPEN = %w[pending submitted].freeze
    LAPSE = OnchainSendVerdict::BLOCKHASH_LAPSE
    # An open row this old has outlived every blockhash many times over. It
    # is closed and reported, so the sweep cannot carry it for ever.
    GIVE_UP_AFTER = 24.hours

    # What the caller may tell the user. `message` is safe to show.
    Outcome = Struct.new(:state, :signature, :username, :message, keyword_init: true) do
      def confirmed? = state == :confirmed
      def terminal? = %i[confirmed failed expired].include?(state)
    end

    # The request is not this user's rename. The message is safe to show; the
    # reason that tripped is in the log only.
    class Refused < StandardError; end
    # Nothing was decided. Ask again shortly.
    class Busy < StandardError; end

    MESSAGES = {
      pending: "Your rename is confirming on Solana.",
      failed: "Solana refused this rename, so your name did not change. Please try again.",
      expired: "The rename was not sent in time, so your name did not change. Please try again.",
      refused: "That transaction did not match your rename, so it was not sent. Please start the rename again.",
      busy: "Solana is busy right now. Please try again in a moment.",
      in_flight: "Your last rename is still confirming on Solana. Please try again in a few minutes.",
      claimed: "Someone is claiming that username right now. Please pick another.",
      name_taken: "That username was taken while your rename confirmed, so your name did not change. Please pick another."
    }.freeze

    def self.rows_for(user)
      PendingTransaction.where(tx_type: TX_TYPE, target: user)
    end

    def self.find(user:, slug:)
      return nil if slug.blank? || user.nil?

      rows_for(user).find_by(slug: slug)
    end

    # Every open rename, settled from the chain. Reads only; zero RPC calls
    # when no rename is open. Returns counts by resulting state.
    def self.sweep(client: nil)
      service = new(client: client)
      PendingTransaction.where(tx_type: TX_TYPE, status: OPEN).order(:id).each_with_object(Hash.new(0)) do |row, counts|
        counts[service.reconcile(row).state] += 1
      rescue StandardError => e
        counts[:error] += 1
        report(e, row)
      end
    end

    def self.report(error, row)
      Rails.logger.error("[rename] #{row&.slug} #{error.class}: #{Solana::Config.redact_message(error.message).to_s[0, 300]}")
      error_log = ErrorLog.capture!(error)
      if row
        error_log.target = row
        error_log.target_name = row.slug
        if row.target
          error_log.parent = row.target
          error_log.parent_name = row.target.try(:slug)
        end
      end
      error_log.save!
    rescue StandardError => e
      Rails.logger.error("[rename] could not record a failure: #{e.class}")
    end

    def initialize(client: nil, relay: nil, vault: nil)
      @client = client
      @relay = relay
      @vault = vault
    end

    # Build the rename wire and record it. Raises Busy when an earlier rename
    # by this user is still in flight: a second wire built now would name the
    # wrong previous-name record and fail on chain at the house's expense.
    def prepare!(user:, username:)
      self.class.rows_for(user).where(status: "submitted").find_each { |row| status(row) }
      raise Busy, MESSAGES[:in_flight] if self.class.rows_for(user).where(status: "submitted").exists?
      raise Refused, MESSAGES[:claimed] if claimed_by_another?(user, username)

      built = vault.build_set_username(user.solana_address, username)
      wire = built.fetch(:serialized_tx)
      signature =
        begin
          Solana::SignedRelay.built_signature(wire)
        rescue Solana::WireMessage::MalformedError
          nil
        end

      PendingTransaction.create!(
        tx_type: TX_TYPE,
        serialized_tx: wire,
        status: "pending",
        target: user,
        initiator_address: user.solana_address,
        # A build fact, beside the signature: the ceiling on the block height
        # this wire can land in, read after the build. Nil when the height
        # cannot be read; the first status read then records it.
        last_valid_block_height: OnchainSendVerdict.blockhash_ceiling(client),
        metadata: { username: username, signature: signature }.to_json
      )
    end

    # The wallet returned signed bytes and the broadcast is ours. Verify that
    # they are this row's rename, simulate, claim, send. Idempotent: a second
    # call for a row that already went out answers its current state and
    # sends nothing.
    def relay!(row, user:, signed_wire:, encoding: :base58)
      assert_owner!(row, user)
      return status(row) unless row.pending?
      raise Refused, MESSAGES[:claimed] if claimed_by_another?(user, username_for(row))

      message =
        begin
          relay.verify!(signed_wire, built_wire: row.serialized_tx, signer: row.initiator_address,
                                     instruction: instruction_pin(row), encoding: encoding)
        rescue Solana::SignedRelay::Refused => e
          Rails.logger.warn("[rename][refused] #{row.slug} user=#{user.id} reason=#{e.message.to_s[0, 300]}")
          raise Refused, MESSAGES[:refused]
        end

      begin
        relay.simulate!(message.to_base64)
      rescue Solana::SignedRelay::SimulationRefused => e
        # Provably unsent, so the row is closed at once and the user may retry.
        Rails.logger.warn("[rename] #{row.slug} simulation refused: #{e.err.inspect.to_s[0, 200]}")
        close(row, "failed")
        return outcome(:failed, row)
      rescue Solana::SignedRelay::SimulationUnavailable
        raise Busy, MESSAGES[:busy]
      end

      signature = message.signature
      return status(row.reload) unless row.claim_for_broadcast!(signature)

      relay.broadcast(message.to_base64, signature: signature)
      outcome(:pending, row, signature: signature)
    end

    # The wallet says it broadcast the rename itself. The only signature it
    # can truthfully report is the one this row already names.
    def report_wallet_broadcast!(row, user:, signature:)
      assert_owner!(row, user)
      expected = expected_signature(row)
      if expected.blank? || signature.to_s != expected
        Rails.logger.warn("[rename][refused] #{row.slug} user=#{user.id} reason=wallet_signature_mismatch")
        raise Refused, MESSAGES[:refused]
      end

      row.claim_for_broadcast!(expected) if row.pending?
      status(row.reload)
    end

    # What the chain says became of this rename. Closes a row that failed or
    # expired. Does NOT write the name: a :confirmed answer here means
    # "landed", and #finalize! is what verifies and records it.
    def status(row)
      return outcome(row.status.to_sym, row) unless OPEN.include?(row.status)

      signature = expected_signature(row)
      return lapse_without_signature(row) if signature.blank?

      read, chain = relay.read_status(signature)
      return outcome(:pending, row, signature: signature) unless read

      # The judgment carries the status it was judged on: the second read's
      # when the first was absent, so the error below is never read off nil.
      judged = judge(row, chain, signature)
      case judged.verdict
      when :landed
        outcome(:confirmed, row, signature: signature)
      when :failed
        Rails.logger.warn("[rename] #{row.slug} failed on chain err=#{judged.err.inspect.to_s[0, 200]}")
        close(row, "failed")
        outcome(:failed, row, signature: signature)
      when :never_landed
        close(row, "expired")
        outcome(:expired, row, signature: signature)
      else
        outcome(:pending, row, signature: signature)
      end
    end

    # Verify the landed transaction and write the name. Safe to call from the
    # user's request and from the sweep at once: the row lock decides, and the
    # loser reads the winner's answer.
    def finalize!(row)
      return outcome(:confirmed, row) if row.confirmed?

      landed = status(row)
      return landed unless landed.confirmed?

      user = row.target
      signature = landed.signature
      collided = nil
      begin
        Solana::TxVerifier.verify!(
          signature: signature,
          instruction_name: "set_username",
          signer_pubkey: row.initiator_address,
          writable_pubkey: user_pda(row.initiator_address),
          instruction_data: vault.set_username_instruction_data(username_for(row)),
          client: client
        )
      rescue Solana::TxVerifier::NotFound
        # The status row is ahead of the transaction index. Ask again.
        return outcome(:pending, row, signature: signature)
      rescue Solana::TxVerifier::VerificationError => e
        Rails.logger.error("[rename] #{row.slug} landed but did not verify: #{e.message.to_s[0, 200]}")
        close(row, "failed")
        return outcome(:failed, row, signature: signature)
      end

      row.with_lock do
        next if row.confirmed?

        if user.nil? || user.solana_address != row.initiator_address
          row.update!(status: "failed")
          next
        end

        # Newest wins: an older rename that is finalized late must not write
        # over the name a later one already set.
        newer = self.class.rows_for(user).where(status: "confirmed").where("id > ?", row.id).exists?
        # `update`, not `update!`: a name another account took while this one
        # confirmed fails validation, and that is an outcome to record, not an
        # error to retry every two minutes. #prepare! keeps two open renames
        # off one name, so this is the narrow case of a name taken by a path
        # that does not come through here. The chain holds the new name and
        # the database keeps the old one; it is reported for an operator.
        unless newer || user.update(username: username_for(row))
          collided = user.errors.full_messages.first
          user.restore_attributes
          row.update!(status: "failed", tx_signature: signature)
          next
        end
        row.update!(status: "confirmed", tx_signature: signature, broadcast_at: row.broadcast_at || Time.current)
      end

      if collided
        self.class.report(RuntimeError.new("rename #{row.slug} landed on chain but the name could not be saved: #{collided}"), row)
        return outcome(:failed, row, signature: signature, message: MESSAGES[:name_taken])
      end
      row.confirmed? ? outcome(:confirmed, row, signature: signature) : outcome(row.status.to_sym, row, signature: signature)
    end

    # #finalize!, for the sweep: the same act, plus the give-up rule.
    def reconcile(row)
      result = finalize!(row)
      return result if result.terminal? || row.created_at > GIVE_UP_AFTER.ago

      close(row, "failed")
      self.class.report(RuntimeError.new("rename #{row.slug} was still unsettled after #{GIVE_UP_AFTER.inspect}; closed"), row)
      outcome(:failed, row)
    end

    private

    def client
      @client ||= Solana::Config.client
    end

    def relay
      @relay ||= Solana::SignedRelay.new(client: client)
    end

    def vault
      @vault ||= Solana::Vault.new(client: client)
    end

    def assert_owner!(row, user)
      return if row && user && row.tx_type == TX_TYPE && row.target == user &&
                row.initiator_address.present? && row.initiator_address == user.solana_address

      Rails.logger.warn("[rename][refused] #{row&.slug} user=#{user&.id} reason=not_owner")
      raise Refused, MESSAGES[:refused]
    end

    # Another account has SENT a rename to this name that is not settled yet.
    # Uniqueness is the database's rule, not the program's, so two wires for
    # one name would both land and only one could be saved. Only a sent rename
    # holds a name: a wire that was built and never signed holds nothing, so
    # nobody can keep a name from others by asking and walking away.
    def claimed_by_another?(user, username)
      wanted = username.to_s.downcase
      PendingTransaction.where(tx_type: TX_TYPE, status: "submitted")
                        .where("created_at > ?", GIVE_UP_AFTER.ago)
                        .where.not(target: user)
                        .any? do |row|
                          username_for(row).downcase == wanted
                        rescue JSON::ParserError
                          false # a row that cannot be read claims nothing; the sweep reports it
                        end
    end

    def username_for(row)
      row.parsed_metadata["username"].to_s
    end

    def expected_signature(row)
      row.tx_signature.presence || row.parsed_metadata["signature"].presence
    end

    def user_pda(wallet_address)
      Solana::Keypair.encode_base58(vault.user_account_pda(wallet_address).first)
    end

    # What the one instruction must be, from facts the server holds about the
    # signed-in user: the program, the exact call for the name on the row, and
    # the two accounts that are this user's (the wallet, then its UserAccount).
    def instruction_pin(row)
      {
        program_id: Solana::Config::PROGRAM_ID,
        data: vault.set_username_instruction_data(username_for(row)),
        leading_accounts: [row.initiator_address, vault.user_account_pda(row.initiator_address).first]
      }
    end

    # ONE VERDICT (OnchainSendVerdict#chain_send_verdict), for a submitted row
    # and a pending one alike. A status or an error counts only at confirmed
    # or finalized, and "expired" needs the chain: the finalized block height
    # past the ceiling recorded at the build. Only the floor differs. A
    # submitted row measures it from the broadcast. A pending row was never
    # reported as sent, so it measures from its creation (PendingAnchor): the
    # wallet may have sent the wire at any moment since.
    def judge(row, chain, signature)
      subject = row.submitted? ? row : PendingAnchor.new(row)
      subject.judge_send(chain, client: client) { relay.reread_status(signature) }
    end

    # A row that names no signature cannot be asked about, so no status can
    # ever show its landing. It is closed only on the same proof, with no
    # status read to make: past the floor, with the finalized block height
    # past its ceiling. Without a readable height it stays pending, and
    # #reconcile's give-up rule is what ends it.
    def lapse_without_signature(row)
      judged = PendingAnchor.new(row)
      judged.ensure_send_ceiling!(client)
      height = OnchainSendVerdict.finalized_block_height(client) if judged.blockhash_lapsed?
      return outcome(:pending, row) unless judged.send_expired?(block_height: height)

      close(row, "expired")
      outcome(:expired, row)
    end

    # A rename row judged from the moment it was BUILT. The ceiling and its
    # recording are the row's own.
    PendingAnchor = Struct.new(:row) do
      include OnchainSendVerdict

      def broadcast_at = row.broadcast_at || row.created_at
      def send_last_valid_block_height = row.send_last_valid_block_height
      def send_ceiling_recordable? = row.send_ceiling_recordable?
      def record_send_ceiling!(height) = row.record_send_ceiling!(height)
    end

    # Guarded on the row still being open, so a close never overwrites a
    # confirmation another request has just written.
    def close(row, status)
      PendingTransaction.where(id: row.id, status: OPEN).update_all(status: status, updated_at: Time.current)
      row.reload
    end

    def outcome(state, row, signature: nil, message: nil)
      state = :failed unless %i[confirmed pending failed expired].include?(state)
      Outcome.new(state: state, signature: signature || expected_signature(row),
                  username: username_for(row), message: message || MESSAGES[state])
    end
  end
end

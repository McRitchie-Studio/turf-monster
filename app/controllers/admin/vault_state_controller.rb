module Admin
  # Vault pause / unpause admin UI (M5, v0.15.0).
  #
  # turf-vault's `pause` / `unpause` need the VaultState signatures their
  # GovernanceConfig thresholds set (v0.26 defaults: pause 2, unpause 3).
  # The server signs as `admin`; the cosigner slots are left empty for
  # Mr. McRitchie's Phantom wallets to fill via the same direct-cosign
  # pattern the Vault Init UI uses (see VaultInitController).
  #
  # Pause is an EMERGENCY action — designed for rapid response when a bug
  # or attack is detected. Don't gate it behind the PendingTransaction
  # queue; the cosigner needs to be present and ready, not async.
  class VaultStateController < ApplicationController
    include OperatorRelayActions

    before_action :require_admin

    # What #relay and #relay_status (OperatorRelayActions) serve on this page.
    RELAY_ACTIONS = %w[pause unpause].freeze

    # Default cosigner shown in the form. Configurable via env in case another
    # of the operator's wallets is the one on hand. Matches the existing
    # Treasury cosign default (Solana::Config::MULTISIG_COSIGNER = Mr. McRitchie).
    def show
      @vault          = Solana::Vault.new.read_vault_state
      # No RPC endpoint goes to this page: the operator's wallet signs in the
      # browser and the server sends (#relay, Solana::OperatorRelay).
      @network        = Solana::Config::NETWORK
      @default_cosigner = Solana::Config::MULTISIG_COSIGNER
      @multisig_signers = Solana::Config::MULTISIG_SIGNERS
      # `pause` and `unpause` no longer need the same number of signatures, so
      # the page renders a plan per action rather than one cosigner control.
      @unpause_plan     = Solana::CosignPlan.new(tx_type: "unpause")
      @eligible_extras  = Solana::CosignPlan.eligible_cosigners - [@default_cosigner]
    end

    # Build a partially-signed `pause` TX. Validates the cosigner is a
    # known multisig signer + a reason is supplied (reason is logged
    # on-chain for incident triage). Answers with the wire and the relay
    # ticket the page hands back to #relay with the signed wire.
    def pause
      rescue_and_log do
        cosigner = params[:cosigner_pubkey].to_s.strip
        reason   = params[:reason].to_s.strip

        # The state read and the blockhash read, under one wall-clock bound
        # (OperatorRelayActions#within_operator_build_budget).
        result = within_operator_build_budget do
          vault = Solana::Vault.new
          state = vault.read_vault_state
          raise "Vault not initialized" unless state
          raise "Vault is already paused" if state[:paused]

          validate_cosigner!(cosigner)
          raise "Reason is required (logged on-chain for triage)" if reason.blank?
          raise "Reason must be ≤ 64 bytes" if reason.bytesize > 64

          vault.build_pause_vault(cosigner_pubkey: cosigner, reason: reason)
        end
        ticket = operator_relay_ticket("pause", result[:serialized_tx], { cosigner: cosigner, reason: reason })
        render json: result.merge(cosigner_pubkey: cosigner, instruction: "pause", relay_ticket: ticket)
      end
    rescue StandardError => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # Build a partially-signed `unpause` TX.
    def unpause
      rescue_and_log do
        cosigner = params[:cosigner_pubkey].to_s.strip
        vault = Solana::Vault.new
        within_operator_build_budget do
          state = vault.read_vault_state
          raise "Vault not initialized" unless state
          raise "Vault is already unpaused" unless state[:paused]
        end

        validate_cosigner!(cosigner)

        # UNPAUSE IS FLOORED AT THREE and is the one path here that rose.
        # `pause` stays at two on purpose — the brake must be easier to pull
        # than the attack it stops — so the two actions on this page now need
        # different numbers of signatures and only this one reserves an extra
        # slot. Lifting the brake is deliberately harder than pulling it: no
        # agent-reachable pair can release its own pause.
        plan   = Solana::CosignPlan.new(tx_type: "unpause")
        extras = plan.validate_extras!(params[:extra_cosigners], primary: cosigner)

        # The signer plan above reads the cache, so it runs outside the bound
        # (Solana::WallClock is for RPC calls only); the build is under its own.
        result = within_operator_build_budget do
          vault.build_unpause_vault(cosigner_pubkey: cosigner, extra_cosigners: extras)
        end
        ticket = operator_relay_ticket("unpause", result[:serialized_tx], { cosigner: cosigner, extras: extras })
        render json: result.merge(cosigner_pubkey: cosigner, instruction: "unpause",
                                  required_signatures: plan.required_signatures,
                                  extra_cosigners: extras, relay_ticket: ticket)
      end
    rescue StandardError => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # Verify the on-chain TX once #relay_status reports it confirmed. Asserts:
    #   - instruction matches what the client claims (pause or unpause)
    #   - cosigner is in the vault signer set AND present as a signer
    #   - the COUNT of extra cosigners matches what the action reserves
    #   - each extra is in the vault signer set AND in a signer slot
    #   - VaultState PDA is writable in the TX
    #
    # ── THE COUNT USED TO BE MISSING, AND THE COUNT IS THE POINT ─────────────
    #
    # This action validated every extra signer it was GIVEN and never that it
    # was given enough. On a v0.26 boot `unpause` needs three vault signatures,
    # so a request naming zero extras proved ONE signature and was recorded as a
    # confirmed unpause — a third of the claim, written down as the whole of it.
    # The count now comes from `CosignPlan#validate_extras!`, the same call
    # `#unpause` sizes its BUILD from and the same one the treasury and
    # authorities confirm paths use, so the four cannot disagree about how many
    # wallets an action takes.
    def confirm
      rescue_and_log do
        cosigner    = params[:cosigner_pubkey].to_s.strip
        tx_sig      = params[:tx_signature].to_s.strip
        instruction = params[:instruction].to_s.strip
        raise "tx_signature required"    if tx_sig.blank?
        raise "Unsupported instruction"  unless %w[pause unpause].include?(instruction)
        # MEMBERSHIP ON THE PRIMARY TOO. The sibling paths check it
        # (`Admin::PendingTransactionsController#require_multisig_cosigner!`);
        # this one only checked it was non-blank, so a key outside the vault set
        # could be recorded as the confirming signer of a landed pause.
        validate_cosigner!(cosigner)

        extras = validated_extras!(instruction, primary: cosigner)

        vault_pda_b58 = Solana::Keypair.encode_base58(Solana::Vault.new.vault_state_pda.first)

        pin = operator_relay_pin(instruction, tx_sig)
        raise "cosigner_pubkey is not the built transaction's" if pin && pin[:facts]["cosigner"] != cosigner

        Solana::TxVerifier.verify!(
          signature: tx_sig,
          instruction_name: instruction,
          signer_pubkey: cosigner,
          writable_pubkey: vault_pda_b58,
          **(pin ? { instruction_data: pin[:instruction_data] } : {})
        )

        # Every extra cosigner must be in a SIGNER SLOT of what landed, not
        # merely named by the request. `unpause` is floored at three, so a
        # confirmation that proves one signature proves a third of the claim.
        extras.each do |extra|
          Solana::TxVerifier.verify!(
            signature: tx_sig,
            instruction_name: instruction,
            signer_pubkey: extra,
            writable_pubkey: nil
          )
        end

        # Bust the navbar badge cache so the 🚨 indicator flips immediately.
        # The transaction is confirmed and verified by now, and a cache store
        # that is down does not turn that into a 422: every action here runs
        # inside CacheFailsafe (OperatorRelayActions).
        Rails.cache.delete(self.class.paused_cache_key)

        render json: { status: "ok", tx_signature: tx_sig, vault_pda: vault_pda_b58 }
      end
    rescue Solana::TxVerifier::VerificationError, StandardError => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # Navbar badge check — shares a single VaultState read with
    # Admin::VaultInitController.vault_uninitialized? via
    # Solana::Vault.cached_vault_state (memoized on Current per request).
    def self.vault_paused?
      Solana::Vault.cached_vault_state&.dig(:paused) || false
    rescue StandardError
      false # never block the navbar render on an RPC blip
    end

    def self.paused_cache_key
      "vault_state:paused:#{Solana::Config::PROGRAM_ID}"
    end

    private

    # The extra cosigners this confirmation claims signed, validated by count,
    # membership and distinctness — the same `CosignPlan` call `#unpause` sized
    # its build from.
    #
    # `pause` IS NOT A COSIGN-PLAN ACTION and must not be forced into one: it
    # never rose above two signatures, reserves no extra slots, and
    # `CosignPlan.new(tx_type: "pause")` raises `InvalidCosignerError` by design
    # (TX_TYPE_ACTIONS refuses an unknown action rather than defaulting it —
    # defaulting is what would reserve zero slots on a three-signature action and
    # hide the very defect this file is closing). So it is answered here:
    # nothing to reserve, and therefore nothing may be CLAIMED either. A request
    # naming extras on `pause` is describing a transaction that cannot exist.
    def validated_extras!(instruction, primary:)
      unless Solana::CosignPlan::TX_TYPE_ACTIONS.key?(instruction)
        named = Array(params[:extra_cosigners]).map { |a| a.to_s.strip }.reject(&:blank?)
        if named.any?
          raise "#{instruction} reserves no extra cosigner slots, so the #{named.length} " \
                "named here cannot have signed it."
        end
        return []
      end

      Solana::CosignPlan.new(tx_type: instruction)
                        .validate_extras!(params[:extra_cosigners], primary: primary)
    end

    def validate_cosigner!(cosigner)
      raise "cosigner_pubkey required" if cosigner.blank?
      raise "Invalid pubkey: #{cosigner}" unless valid_base58_pubkey?(cosigner)
      raise "Cosigner not in multisig set" unless Solana::Config::MULTISIG_SIGNERS.include?(cosigner)
    end

    def valid_base58_pubkey?(str)
      Solana::Keypair.decode_base58(str).bytesize == 32
    rescue StandardError
      false
    end
  end
end

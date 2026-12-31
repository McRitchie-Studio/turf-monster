class ProofOfReservesController < ApplicationController
  skip_before_action :require_authentication

  # The SERVER reads the chain here (Solana::ReserveReader): one batched call
  # through the app's own RPC provider, cached for a short while. The browser
  # is handed the figures and the Explorer links, never an RPC endpoint. A read
  # that fails renders "balance unavailable", never a zero.
  def show
    contests = Contest.listed
                      .where.not(onchain_contest_id: nil)
                      .order(created_at: :desc)

    # v0.16: there is no single shared USDC vault. Each contest's reserve sits
    # in its own prize_pool token account, so each row names two accounts.
    vault = Solana::Vault.new
    payloads = contests.map { |c| contest_payload(c, vault) }

    @page_config = {
      program_id: Solana::Config::PROGRAM_ID,
      usdc_mint:  Solana::Config::USDC_MINT,
      network:    Solana::Config::NETWORK,
      contests:   payloads
    }
    @reserves = Solana::ReserveReader.snapshot(payloads.map { |c| reserve_target(c) })
  end

  private

  def contest_payload(c, vault)
    prize_pool_bytes, _bump = vault.prize_pool_pda(c.slug)
    {
      slug:                c.slug,
      name:                c.name,
      contest_pda:         c.onchain_contest_id,
      prize_pool_pda:      Solana::Keypair.encode_base58(prize_pool_bytes),
      create_tx_signature: c.onchain_tx_signature,
      created_label:       c.created_at.strftime("%B %Y")
    }
  end

  def reserve_target(payload)
    Solana::ReserveReader::Target.new(**payload.slice(:slug, :contest_pda, :prize_pool_pda))
  end
end

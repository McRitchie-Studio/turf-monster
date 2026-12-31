# frozen_string_literal: true

require "test_helper"

# A SERVER-FUNDED CREATE THAT LANDED BUT ERRORED IS ADOPTED, NOT DELETED
# (contest-create-checks-before-delete).
#
# End to end through the real pieces: Contest#create_onchain_with_rollback! →
# the REAL Solana::Vault#create_contest_server_funded (simulate, write-ahead,
# send) → Contests::PendingReconciler reading the chain. Only the RPC client is
# stubbed, and it plays a chain on which the send's answer was lost: the
# transaction went through, the reply did not.
#
# Before this task the row was destroyed on that error, leaving a funded
# on-chain contest with no Rails row.
class ContestServerFundedCreateAdoptTest < ActiveSupport::TestCase
  BLOCKHASH = Solana::Keypair.encode_base58("\x09".b * 32)

  # The chain as the RPC reports it. `landed:` puts the Contest account at its
  # PDA once the send has been attempted; `send_raises:` is what the client
  # raises from sendTransaction regardless.
  class ChainRpc
    attr_reader :sends
    attr_accessor :block_height

    def initialize(landed:, send_raises:, simulation: { "err" => nil }, block_height: 1_000)
      @landed = landed
      @send_raises = send_raises
      @simulation = simulation
      @block_height = block_height
      @sends = 0
      @accounts = {}
    end

    # nil is a node that cannot answer its height.
    def get_block_height(**)
      raise Solana::Client::RpcError, "getBlockHeight failed" if @block_height.nil?

      @block_height
    end

    def get_latest_blockhash(**) = BLOCKHASH
    def simulate_transaction(_wire, **) = @simulation

    def send_transaction(_wire, **)
      @sends += 1
      @accounts[:contest] = true if @landed
      raise @send_raises
    end

    def confirm_transaction(_sig, **)
      { "value" => [nil] } # the status lookup has not indexed it (or it never landed)
    end

    def get_account_info(_pda, **)
      { "value" => (@accounts[:contest] ? { "data" => ["", "base64"], "owner" => "program" } : nil) }
    end
  end

  def http_error(status)
    Solana::Client::HttpError.new("HTTP #{status} from RPC: upstream error", code: status)
  end

  def vault_on(rpc)
    vault = Solana::Vault.new(client: rpc)
    vault.define_singleton_method(:sleep) { |*| nil }
    vault
  end

  def new_contest(slug)
    Contest.create!(
      name: slug.titleize, slug: slug, slate: slates(:one), status: :open,
      contest_type: "small", entry_fee_cents: 19_00, max_entries: 5
    )
  end

  def run_create(contest, vault)
    Solana::Vault.stub(:new, vault) { contest.create_onchain_with_rollback! }
  end

  {
    "the new HttpError (502 after the gem's retries)" => -> { http_error(502) },
    "the old RpcError (read timeout)" => -> { Solana::Client::RpcError.new("Network error: Net::ReadTimeout") }
  }.each_with_index do |(label, error), i|
    test "a stubbed create that landed but errored with #{label} is adopted from chain" do
      contest = new_contest("landed-but-errored-#{i}")
      rpc = ChainRpc.new(landed: true, send_raises: instance_exec(&error))
      vault = vault_on(rpc)

      run_create(contest, vault) # adopted: create! returns normally

      contest.reload
      assert_equal "open", contest.status, "adopted with the status the caller asked for"
      assert_equal Solana::Keypair.encode_base58(vault.contest_pda(contest.slug).first), contest.onchain_contest_id
      assert contest.onchain_tx_signature.present?, "the signature written ahead of the send is kept"
      assert contest.accepts_usdt?
      assert_equal 1, rpc.sends, "adopting reads the chain; it never sends the create again"
    end
  end

  # ── CONTROLS: the same failure on a chain that says otherwise ─────────────

  test "CONTROL — the same error with nothing on chain keeps the row pending, then the sweep removes it on a confirmed miss" do
    contest = new_contest("errored-not-landed")
    rpc = ChainRpc.new(landed: false, send_raises: http_error(503))
    vault = vault_on(rpc)

    assert_raises(Contest::OnchainCreateUncertain) { run_create(contest, vault) }
    assert_equal "pending", contest.reload.status, "not adopted (nothing is there) and not deleted (it may still land)"

    ceiling = contest.onchain_last_valid_block_height
    assert_equal 1_000 + OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS + OnchainSendVerdict::BLOCKHASH_CEILING_MARGIN, ceiling,
                 "the first read after the send records the height the create can last land in"

    travel 15.minutes do
      # Fifteen minutes of silence is not a miss: height unread, then AT the ceiling.
      [nil, ceiling].each do |height|
        rpc.block_height = height
        stats = Contests::PendingReconciler.run(vault: vault)
        assert_equal 1, stats[:skipped], "block height #{height.inspect}: the create may still land"
        assert Contest.exists?(contest.id)
      end

      rpc.block_height = ceiling + 1
      stats = Contests::PendingReconciler.run(vault: vault)
      assert_equal 1, stats[:deleted], "no PDA, the signature still unseen, and the chain past its last valid height"
    end
    assert_not Contest.exists?(contest.id)
  end

  # The write-ahead stamp is update_columns, so the before_save that clears a
  # ceiling when the signature changes does not run for it. The stamp clears
  # the ceiling itself: a ceiling left from an earlier wire would let the
  # sweep call THIS create dead while it can still land.
  test "the write-ahead stamp drops a ceiling left by an earlier wire; the new create gets its own" do
    contest = new_contest("stale-create-ceiling")
    contest.update_columns(onchain_last_valid_block_height: 5)
    rpc = ChainRpc.new(landed: false, send_raises: http_error(503))

    assert_raises(Contest::OnchainCreateUncertain) { run_create(contest, vault_on(rpc)) }

    contest.reload
    assert contest.onchain_tx_signature.present?
    assert_equal 1_000 + OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS + OnchainSendVerdict::BLOCKHASH_CEILING_MARGIN,
                 contest.onchain_last_valid_block_height, "the old wire's ceiling (5) must not survive the new signature"
  end

  test "CONTROL — a refused simulation deletes the row and sends nothing" do
    contest = new_contest("refused-before-send")
    rpc = ChainRpc.new(landed: true, send_raises: http_error(503),
                       simulation: { "err" => { "InstructionError" => [0, { "Custom" => 1 }] } })

    assert_raises(RuntimeError) { run_create(contest, vault_on(rpc)) }

    assert_not Contest.exists?(contest.id)
    assert_equal 0, rpc.sends
  end
end

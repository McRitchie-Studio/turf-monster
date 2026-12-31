require "test_helper"

# [unit] Cdp::OfframpRelayVerifyJob: the Phantom cash-out's outcome, learned
# without the page. It reads the chain and nothing else.
class Cdp::OfframpRelayVerifyJobTest < ActiveJob::TestCase
  setup do
    @user = users(:jordan)
  end

  def ramp(**attrs)
    CdpRampTransaction.create!({
      user: @user, direction: "offramp", wallet_mode: "web3",
      wallet_address: Solana::Keypair.generate.address, status: "sending",
      sent_signature: "RelayedSig222", broadcast_at: 20.seconds.ago,
      to_address: Solana::Keypair.generate.address,
      sell_amount_value: BigDecimal("19"), sell_amount_currency: "USDC",
      cashout_deadline_at: 25.minutes.from_now
    }.merge(attrs))
  end

  # `block_height:` is the getBlockHeight answer; nil makes the read fail.
  def run_job(row, statuses: {}, status_raises: nil, block_height: nil)
    client = FakeSolanaClient.new(statuses, status_raises: status_raises, block_height: block_height)
    Solana::Client.stub :new, ->(*) { client } do
      Cdp::OfframpRelayVerifyJob.perform_now(ramp_id: row.id)
    end
    client
  end

  test "a send that landed is recorded and the Coinbase poll is nudged" do
    row = ramp

    assert_enqueued_with(job: Cdp::OfframpPollJob) do
      run_job(row, statuses: { "RelayedSig222" => { "err" => nil, "confirmationStatus" => "finalized" } })
    end

    assert row.reload.sent?
    assert_equal "RelayedSig222", row.sent_signature
  end

  test "a send still in flight is asked about again" do
    row = ramp

    assert_enqueued_with(job: Cdp::OfframpRelayVerifyJob, args: [{ ramp_id: row.id }]) { run_job(row) }
    assert row.reload.sending?
  end

  test "a status read that fails is asked again, never read as dead" do
    row = ramp(broadcast_at: 6.minutes.ago)

    assert_enqueued_with(job: Cdp::OfframpRelayVerifyJob) { run_job(row, status_raises: "HTTP 429") }
    assert row.reload.sending?
  end

  test "a failed or expired send is left for the user's own retry: nothing is rewound, built or sent" do
    failed = ramp
    expired = ramp(sent_signature: "RelayedSig333", broadcast_at: 6.minutes.ago, last_valid_block_height: 1_000)
    final_error = { "err" => { "InstructionError" => [0, "Custom"] }, "confirmationStatus" => "confirmed" }

    assert_no_enqueued_jobs do
      client = run_job(failed, statuses: { "RelayedSig222" => final_error })
      assert_empty client.sent_transactions
      client = run_job(expired, block_height: 1_001)
      assert_empty client.sent_transactions
    end

    assert failed.reload.sending?
    assert_equal "RelayedSig222", failed.sent_signature
    assert_equal 0, failed.failed_send_count, "the counted re-arm belongs to the cosign the user asks for"
    assert expired.reload.sending?
  end

  # Neither is a verdict, so the job keeps asking: an error seen only at
  # processed, and silence past five minutes with no proof from the chain.
  test "an error at processed, or silence the chain has not proved dead, is asked about again" do
    forked = ramp
    silent = ramp(sent_signature: "RelayedSig333", broadcast_at: 6.minutes.ago, last_valid_block_height: 1_000)
    processed_error = { "err" => { "InstructionError" => [0, "Custom"] }, "confirmationStatus" => "processed" }

    assert_enqueued_with(job: Cdp::OfframpRelayVerifyJob, args: [{ ramp_id: forked.id }]) do
      run_job(forked, statuses: { "RelayedSig222" => processed_error }, block_height: 9_999)
    end
    [nil, 1_000].each do |height|
      assert_enqueued_with(job: Cdp::OfframpRelayVerifyJob, args: [{ ramp_id: silent.id }]) do
        run_job(silent, block_height: height)
      end
    end
  end

  test "it stops asking once the send window and its grace have passed" do
    row = ramp(cashout_deadline_at: 11.minutes.ago, broadcast_at: 1.minute.ago)

    assert_no_enqueued_jobs { run_job(row) }
  end

  test "it touches only a Phantom cash-out that is sending with a signature" do
    managed = ramp(wallet_mode: "web2", wallet_address: Solana::Keypair.generate.address)
    done = ramp(status: "sent", sent_signature: "RelayedSig444")
    unsigned = ramp(sent_signature: nil)

    [managed, done, unsigned].each do |row|
      client = run_job(row)
      assert_empty client.status_calls, "no provider call for #{row.status}/#{row.wallet_mode}"
    end
    assert_no_enqueued_jobs
  end
end

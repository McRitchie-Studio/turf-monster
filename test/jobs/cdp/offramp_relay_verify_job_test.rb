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

  def run_job(row, statuses: {}, status_raises: nil)
    client = FakeSolanaClient.new(statuses, status_raises: status_raises)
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
    expired = ramp(sent_signature: "RelayedSig333", broadcast_at: 6.minutes.ago)

    assert_no_enqueued_jobs do
      client = run_job(failed, statuses: { "RelayedSig222" => { "err" => { "InstructionError" => [0, "Custom"] } } })
      assert_empty client.sent_transactions
      client = run_job(expired)
      assert_empty client.sent_transactions
    end

    assert failed.reload.sending?
    assert_equal "RelayedSig222", failed.sent_signature
    assert_equal 0, failed.failed_send_count, "the counted re-arm belongs to the cosign the user asks for"
    assert expired.reload.sending?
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

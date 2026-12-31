require "test_helper"
require "minitest/mock"

# [integration] Contests::SettlementReconciler: a broadcast settle is moved on
# from what the chain says, and its contest with it. Solana::TxVerifier runs
# unstubbed against a real getTransaction shape; only the RPC is stood in.
class Contests::SettlementReconcilerTest < ActiveJob::TestCase
  include SettlementScenario

  SIGNATURE = "SweepSettleSig11111111111111111111111111111111111111111111111111".freeze

  setup do
    @contest = settlement_contest
    @winner = settlement_entry(@contest, score: 100.0)
    settlement_entry(@contest, score: 90.0)
    grade_onchain!(@contest)
    @tx = broadcast_settlement!(@contest, signature: SIGNATURE)
  end

  def reconcile(chain) = Contests::SettlementReconciler.call(@tx, vault: chain)

  def landed_chain(**info)
    Chain.new(statuses: { SIGNATURE => landed_status },
              transactions: { SIGNATURE => settle_transaction_info(account: @contest.onchain_contest_id, **info) })
  end

  test "confirmed_settles: a confirmed signature settles the contest, confirms the row and writes the pointers" do
    chain = landed_chain

    result = nil
    assert_enqueued_jobs(2, only: WinnerNotificationJob) { result = reconcile(chain) }

    assert_equal :settled, result.status
    @contest.reload
    assert_equal "settled", @contest.status
    assert @contest.onchain_settled?
    assert_nil @contest.settlement_error
    assert_equal ["confirmed", SIGNATURE], [@tx.reload.status, @tx.tx_signature]
    assert_equal [Solana::Config::MULTISIG_COSIGNER], @tx.cosigner_addresses, "the signer is read off the chain"
    pointers = TransactionLog.where(source: @contest, transaction_type: "payout")
    assert_equal [[SIGNATURE, nil]] * 2, pointers.pluck(:onchain_tx, :amount_cents)
    assert_empty chain.client.sent_transactions, "the reconciler never sends"
  end

  test "unconfirmed_stays_pending: a signature with no status that can still land changes nothing" do
    @tx.update_columns(broadcast_at: 1.minute.ago)

    result = nil
    assert_no_enqueued_jobs(only: WinnerNotificationJob) { result = reconcile(Chain.new) }

    assert_equal :pending, result.status
    assert_equal "settlement_pending", @contest.reload.status
    assert_nil @contest.settlement_error
    assert_equal ["submitted", SIGNATURE], [@tx.reload.status, @tx.tx_signature]
    assert_equal 0, TransactionLog.where(source: @contest).count
  end

  test "a settle that landed and failed stays settlement_pending with the reason, and the row can be rebuilt" do
    chain = Chain.new(statuses: { SIGNATURE => failed_status(6047) }, contest_status: "Open")

    result = reconcile(chain)

    assert_equal :failed, result.status
    assert_equal ["finalized"], chain.contest_reads
    @contest.reload
    assert_equal "settlement_pending", @contest.status
    refute @contest.onchain_settled?
    assert_match "landed and failed on chain", @contest.settlement_error
    assert_match "6047", @contest.settlement_error
    assert_equal ["pending", nil], [@tx.reload.status, @tx.tx_signature]
    assert_equal 300_00, @winner.reload.payout_cents, "the proposal survives for the retry"
    assert_equal 0, TransactionLog.where(source: @contest).count
  end

  # ── a signature with no status, past its blockhash window ────────────────
  # The contest account at `finalized` decides. No status alone decides nothing.

  def lapsed!(chain)
    @tx.update_columns(broadcast_at: 10.minutes.ago)
    reconcile(chain)
  end

  def assert_row_kept!
    assert_equal ["submitted", SIGNATURE], [@tx.reload.status, @tx.tx_signature], "the row keeps its signature"
  end

  def refute_nothing_was_paid!
    refute_match(/Nothing was paid/, @contest.reload.settlement_error.to_s)
  end

  test "no status, a Settled account and an unreadable settle: nothing is recorded under an unverified signature" do
    assert_no_enqueued_jobs(only: WinnerNotificationJob) { assert_equal :pending, lapsed!(Chain.new(contest_status: "Settled")).status }

    assert_equal "settlement_pending", @contest.reload.status
    assert_match "cannot be read on chain yet", @contest.settlement_error
    refute_nothing_was_paid!
    assert_row_kept!
    assert_equal 0, TransactionLog.where(source: @contest).count
  end

  test "no status and a Settled account: the contest is settled under the row's verified signature, and no rewind" do
    chain = Chain.new(contest_status: "Settled",
                      transactions: { SIGNATURE => settle_transaction_info(account: @contest.onchain_contest_id) })

    result = nil
    assert_enqueued_jobs(2, only: WinnerNotificationJob) { result = lapsed!(chain) }

    assert_equal :settled, result.status
    assert_equal ["finalized"], chain.contest_reads, "the account is read at finalized"
    @contest.reload
    assert_equal "settled", @contest.status
    assert @contest.onchain_settled?
    assert_nil @contest.settlement_error
    assert_equal ["confirmed", SIGNATURE], [@tx.reload.status, @tx.tx_signature]
    assert_equal [SIGNATURE] * 2, TransactionLog.where(source: @contest, transaction_type: "payout").pluck(:onchain_tx)
    assert_empty chain.client.sent_transactions
  end

  test "no status, a Settled account and a readable settle: the signers are read off the transaction" do
    chain = Chain.new(contest_status: "Settled",
                      transactions: { SIGNATURE => settle_transaction_info(account: @contest.onchain_contest_id) })

    assert_equal :settled, lapsed!(chain).status
    assert_equal [Solana::Config::MULTISIG_COSIGNER], @tx.reload.cosigner_addresses
  end

  test "no status, a Settled account and a readable transaction that is not this settle: never settled, never rewound" do
    chain = Chain.new(contest_status: "Settled",
                      transactions: { SIGNATURE => settle_transaction_info(account: EnteredOnchain.random_wallet) })

    result = nil
    assert_no_enqueued_jobs(only: WinnerNotificationJob) { result = lapsed!(chain) }

    assert_equal :unverified, result.status
    assert_equal "settlement_pending", @contest.reload.status
    assert_row_kept!
    refute_nothing_was_paid!
  end

  %w[Open Locked].each do |status|
    test "no status and a #{status} account at finalized: the row rewinds with the expiry as the reason" do
      chain = Chain.new(contest_status: status)

      result = lapsed!(chain)

      assert_equal :expired, result.status
      assert_equal ["finalized"], chain.contest_reads
      assert_equal "settlement_pending", @contest.reload.status
      assert_match "expired", @contest.settlement_error
      assert_match "Nothing was paid", @contest.settlement_error
      assert_equal ["pending", nil], [@tx.reload.status, @tx.tx_signature]
    end
  end

  # The wall clock alone never rewinds: ten minutes of silence with a block
  # height that cannot be read, or is not past the row's ceiling, is a settle
  # that can still land. The contest account is not even consulted.
  [nil, SettlementScenario::CEILING].each do |height|
    test "no status past the floor with block height #{height.inspect}: still pending, nothing rewinds" do
      chain = Chain.new(contest_status: "Open", block_height: height)

      result = lapsed!(chain)

      assert_equal :pending, result.status
      assert_empty chain.contest_reads
      assert_nil @contest.reload.settlement_error
      assert_row_kept!
    end
  end

  test "no status and an account read that fails: nothing changes" do
    chain = Chain.new(contest_raises: "429 Too Many Requests")

    result = nil
    assert_no_enqueued_jobs(only: WinnerNotificationJob) { result = lapsed!(chain) }

    assert_equal :held, result.status
    assert_equal ["finalized"], chain.contest_reads
    assert_equal "settlement_pending", @contest.reload.status
    assert_nil @contest.settlement_error
    assert_row_kept!
  end

  [nil, "Cancelled", "Unknown"].each do |status|
    test "no status and an account that reads #{status.inspect}: nothing changes" do
      result = lapsed!(Chain.new(contest_status: status))

      assert_equal :held, result.status
      assert_equal "settlement_pending", @contest.reload.status
      assert_nil @contest.settlement_error
      assert_row_kept!
    end
  end

  test "a failed signature and a Settled account: another transaction paid, so no rewind and no retry reason" do
    chain = Chain.new(statuses: { SIGNATURE => failed_status(6047) }, contest_status: "Settled")

    result = nil
    assert_no_enqueued_jobs(only: WinnerNotificationJob) { result = reconcile(chain) }

    assert_equal :unverified, result.status
    assert_equal "settlement_pending", @contest.reload.status
    assert_match "reads Settled on chain", @contest.settlement_error
    assert_row_kept!
    refute_nothing_was_paid!
    assert_equal 0, TransactionLog.where(source: @contest).count
  end

  # THE VERDICT CARRIES THE STATUS IT WAS JUDGED ON. The first status read is
  # absent, the chain is past the row's ceiling, and the SECOND read shows the
  # settle failed at finalized. Everything after the verdict reads that
  # status, never the first (nil) one.
  def failure_on_second_read(code = 6047)
    failed = failed_status(code)
    { SIGNATURE => ->(read) { read >= 2 ? failed : nil } }
  end

  test "a failure seen only on the second status read rewinds the row with the chain's own error as the reason" do
    chain = Chain.new(statuses: failure_on_second_read, contest_status: "Open")

    result = assert_nothing_raised { lapsed!(chain) }

    assert_equal :failed, result.status
    assert_equal ["pending", nil], [@tx.reload.status, @tx.tx_signature]
    assert_match "landed and failed", @contest.reload.settlement_error
    assert_match "6047", @contest.settlement_error, "the reason names the judged status's error"
    assert_match "Nothing was paid", @contest.settlement_error
  end

  # The row's signature FAILED and the account reads Settled: another
  # transaction paid. The verdict is read off the judged (second) status, so
  # the reconciler answers "another transaction paid" without asking the
  # verifier, even when the verifier would pass (the stubbed transaction here
  # carries no error, which no failed transaction on a real chain does).
  #
  # WHAT THE OLD CODE DID, stated exactly. It did NOT record a failed settle
  # as paid. Judged on the first (nil) status, this case read as "no status
  # and a Settled account" and went on to verify the row's signature, and
  # Solana::TxVerifier refuses a transaction that carries an error. The old
  # fault was in the test above, where the contest reads Open: the rewind
  # read the error off the first (nil) status and raised NoMethodError.
  test "a failure seen only on the second read and a Settled account: never recorded under the failed signature" do
    chain = Chain.new(statuses: failure_on_second_read, contest_status: "Settled",
                      transactions: { SIGNATURE => settle_transaction_info(account: @contest.onchain_contest_id) })

    result = nil
    assert_no_enqueued_jobs(only: WinnerNotificationJob) { result = lapsed!(chain) }

    assert_equal :unverified, result.status
    assert_equal "settlement_pending", @contest.reload.status
    assert_match "reads Settled on chain", @contest.settlement_error
    assert_row_kept!
    refute_nothing_was_paid!
    assert_equal 0, TransactionLog.where(source: @contest).count
  end

  test "a failed signature and an account read that fails: nothing changes" do
    chain = Chain.new(statuses: { SIGNATURE => failed_status(6047) }, contest_raises: "timeout")

    assert_equal :held, reconcile(chain).status
    assert_nil @contest.reload.settlement_error
    assert_row_kept!
  end

  test "an unreadable chain is not a verdict, however old the broadcast" do
    @tx.update_columns(broadcast_at: 3.days.ago)

    result = reconcile(Chain.new(status_raises: "429 Too Many Requests"))

    assert_equal :unreadable, result.status
    assert_equal ["submitted", SIGNATURE], [@tx.reload.status, @tx.tx_signature]
    assert_equal "settlement_pending", @contest.reload.status
    assert_nil @contest.settlement_error
  end

  test "a landed transaction that does not write this contest is never settled and never rewound" do
    chain = Chain.new(statuses: { SIGNATURE => landed_status },
                      transactions: { SIGNATURE => settle_transaction_info(account: EnteredOnchain.random_wallet) })

    result = nil
    assert_no_enqueued_jobs(only: WinnerNotificationJob) { result = reconcile(chain) }

    assert_equal :unverified, result.status
    @contest.reload
    assert_equal "settlement_pending", @contest.status
    assert_match "could not be verified", @contest.settlement_error
    assert_equal ["submitted", SIGNATURE], [@tx.reload.status, @tx.tx_signature], "it is on chain: no rebuild"
  end

  test "a landed transaction that is not a settle_contest is never settled" do
    result = reconcile(landed_chain(instruction: "cancel_contest"))

    assert_equal :unverified, result.status
    assert_equal "settlement_pending", @contest.reload.status
    assert_equal "submitted", @tx.reload.status
  end

  test "a landed signature the node cannot show yet is asked again" do
    result = reconcile(Chain.new(statuses: { SIGNATURE => landed_status }))

    assert_equal :pending, result.status
    assert_equal "settlement_pending", @contest.reload.status
    assert_nil @contest.settlement_error
    assert_equal "submitted", @tx.reload.status
  end

  test "a landed settle whose contest account does not read Settled yet is asked again" do
    chain = Chain.new(statuses: { SIGNATURE => landed_status }, contest_status: "Open",
                      transactions: { SIGNATURE => settle_transaction_info(account: @contest.onchain_contest_id) })

    assert_equal :pending, reconcile(chain).status
    assert_equal "settlement_pending", @contest.reload.status
    assert_equal "submitted", @tx.reload.status
  end

  test "a verified settle whose contest account is already closed still settles" do
    chain = Chain.new(statuses: { SIGNATURE => landed_status }, contest_status: nil,
                      transactions: { SIGNATURE => settle_transaction_info(account: @contest.onchain_contest_id) })

    assert_equal :settled, reconcile(chain).status
    assert_equal "settled", @contest.reload.status
  end

  test "a verified settle for a contest this app does not hold as graded is left for a person" do
    @contest.update_columns(status: "open")

    result = reconcile(landed_chain)

    assert_equal :ungraded, result.status
    assert_equal "open", @contest.reload.status
    assert_equal ["submitted", SIGNATURE], [@tx.reload.status, @tx.tx_signature]
  end

  test "a row that is not a broadcast settle is left alone without a chain read" do
    @tx.rewind_broadcast!(SIGNATURE)
    chain = Chain.new

    assert_equal :idle, reconcile(chain).status
    assert_empty chain.client.status_calls
  end
end

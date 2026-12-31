require "test_helper"

class CdpRampTransactionTest < ActiveSupport::TestCase
  def build_ramp(attrs = {})
    CdpRampTransaction.new({
      user: users(:alex),
      direction: "onramp",
      wallet_address: "So1anaPubkey111",
      wallet_mode: "web3"
    }.merge(attrs))
  end

  test "valid with defaults: initiated status, USDC asset, solana network" do
    ramp = build_ramp
    assert ramp.valid?
    assert ramp.initiated?
    assert_equal "USDC", ramp.asset
    assert_equal "solana", ramp.network
  end

  test "assigns partner_user_ref tm-<user_id>-<id> after create" do
    ramp = build_ramp
    ramp.save!
    assert_equal "tm-#{ramp.user_id}-#{ramp.id}", ramp.partner_user_ref
    assert ramp.partner_user_ref.length < 50
  end

  test "does not clobber a preset partner_user_ref" do
    ramp = build_ramp(partner_user_ref: "custom-ref")
    ramp.save!
    assert_equal "custom-ref", ramp.partner_user_ref
  end

  test "partner_user_ref must be unique and under 50 chars" do
    build_ramp(partner_user_ref: "dup-ref").save!
    dup = build_ramp(partner_user_ref: "dup-ref")
    assert_not dup.valid?
    assert dup.errors[:partner_user_ref].any?

    long = build_ramp(partner_user_ref: "x" * 50)
    assert_not long.valid?
  end

  test "requires direction, wallet_address, and wallet_mode" do
    assert_not build_ramp(wallet_address: nil).valid?
    assert_not build_ramp(wallet_mode: nil).valid?
    assert_raises(ArgumentError) { build_ramp(direction: "sideways") }
  end

  test "status enum covers the local lifecycle and rejects unknown values" do
    ramp = build_ramp
    %w[initiated token_minted returned cdp_created sending sent success failed expired abandoned].each do |status|
      ramp.status = status
      assert ramp.valid?, "expected #{status} to be a valid status"
    end
    assert_raises(ArgumentError) { ramp.status = "locked" }
  end

  test "terminal? is true only for success/failed/expired/abandoned" do
    ramp = build_ramp
    %w[success failed expired abandoned].each do |status|
      ramp.status = status
      assert ramp.terminal?, "#{status} should be terminal"
    end
    %w[initiated token_minted returned cdp_created sending sent].each do |status|
      ramp.status = status
      assert_not ramp.terminal?, "#{status} should not be terminal"
    end
  end

  test "coinbase_transaction_id is unique when present, multiple nils allowed" do
    build_ramp.save!
    build_ramp.save! # second nil coinbase_transaction_id is fine

    build_ramp(coinbase_transaction_id: "cb-tx-1").save!
    dup = build_ramp(coinbase_transaction_id: "cb-tx-1")
    assert_not dup.valid?
  end

  test "sell_amount returns a BigDecimal, never a Float" do
    ramp = build_ramp(direction: "offramp", sell_amount_value: "25.000001", sell_amount_currency: "USDC")
    ramp.save!
    assert_instance_of BigDecimal, ramp.sell_amount
    assert_equal BigDecimal("25.000001"), ramp.sell_amount

    assert_nil build_ramp.sell_amount
  end

  test "wallet_mode enum distinguishes managed (web2) from Phantom (web3)" do
    assert build_ramp(wallet_mode: "web2").wallet_web2?
    assert build_ramp(wallet_mode: "web3").wallet_web3?
  end

  test "active scope excludes terminal rows" do
    live = build_ramp.tap(&:save!)
    done = build_ramp(status: "success").tap(&:save!)
    assert_includes CdpRampTransaction.active, live
    assert_not_includes CdpRampTransaction.active, done
  end

  test "slug reads partner_user_ref (ErrorLog target compatibility)" do
    ramp = build_ramp.tap(&:save!)
    assert_equal ramp.partner_user_ref, ramp.slug
  end

  # ── State transitions ──────────────────────────────────────────────────────

  test "mark_token_minted! advances only from initiated" do
    ramp = build_ramp.tap(&:save!)
    assert ramp.mark_token_minted!
    assert ramp.token_minted?
    assert_not ramp.mark_token_minted!, "second call is a refused no-op"
  end

  test "mark_returned! stamps returned_at once and never rewinds the lifecycle" do
    ramp = build_ramp(status: "token_minted").tap(&:save!)
    assert ramp.mark_returned!
    assert ramp.returned?
    first_returned_at = ramp.returned_at
    assert first_returned_at.present?

    travel_to 5.minutes.from_now do
      assert ramp.mark_returned! # revisit — idempotent
      assert_equal first_returned_at.to_i, ramp.returned_at.to_i
    end

    ramp.update!(status: "cdp_created")
    assert ramp.mark_returned!
    assert ramp.cdp_created?, "a return hit must not downgrade cdp_created"

    ramp.update!(status: "success")
    assert_not ramp.mark_returned!, "terminal rows refuse the transition"
  end

  test "mark_cdp_created! advances only from pre-CDP statuses" do
    %w[initiated token_minted returned].each do |status|
      ramp = build_ramp(status: status).tap(&:save!)
      assert ramp.mark_cdp_created!, "#{status} → cdp_created should be allowed"
      assert ramp.cdp_created?
    end

    %w[sending sent success].each do |status|
      ramp = build_ramp(status: status).tap(&:save!)
      assert_not ramp.mark_cdp_created!, "#{status} must not rewind to cdp_created"
      assert_equal status, ramp.status
    end
  end

  test "mark_success!/mark_failed!/mark_expired! refuse to flip an already-terminal row" do
    ramp = build_ramp(status: "sent").tap(&:save!)
    assert ramp.mark_success!
    assert ramp.success?
    assert_not ramp.mark_failed!
    assert_not ramp.mark_expired!
    assert ramp.success?, "terminal states never overwrite each other"
  end

  test "mark_sending! persists the signature with the status flip, only from cdp_created" do
    ramp = build_ramp(direction: "offramp", status: "cdp_created").tap(&:save!)
    assert ramp.mark_sending!("Sig111")
    assert ramp.sending?
    assert_equal "Sig111", ramp.sent_signature
    assert ramp.broadcast_at.present?, "stamps the broadcast-attempt time (the blockhash-lapse anchor)"
    assert_in_delta Time.current.to_f, ramp.broadcast_at.to_f, 5

    first_broadcast_at = ramp.broadcast_at
    assert ramp.mark_sending!("Sig111"), "same-signature retry is an idempotent yes"
    assert_equal first_broadcast_at, ramp.broadcast_at, "an idempotent retry must not move the broadcast anchor"
    assert_not ramp.mark_sending!("Sig222"), "a different signature must not overwrite an in-flight send"
    assert_equal "Sig111", ramp.sent_signature

    fresh = build_ramp(direction: "offramp", status: "returned").tap(&:save!)
    assert_not fresh.mark_sending!("SigX"), "no send before cdp_created"
    assert_not fresh.mark_sending!(nil), "blank signature refused"
  end

  test "mark_sent! advances from sending or cdp_created and protects the recorded signature" do
    managed = build_ramp(direction: "offramp", status: "sending", sent_signature: "Sig111").tap(&:save!)
    assert managed.mark_sent!
    assert managed.sent?
    assert_equal "Sig111", managed.sent_signature
    assert managed.mark_sent!, "idempotent"
    assert_not managed.mark_sent!("Other"), "refuses to overwrite a different signature"

    phantom = build_ramp(direction: "offramp", status: "cdp_created").tap(&:save!)
    assert phantom.mark_sent!("ClientSig"), "Phantom mode reports straight from cdp_created"
    assert phantom.sent?
    assert_equal "ClientSig", phantom.sent_signature

    early = build_ramp(direction: "offramp", status: "returned").tap(&:save!)
    assert_not early.mark_sent!("SigX")
  end

  test "reset_failed_send! is the one deliberate rewind — sending only" do
    ramp = build_ramp(direction: "offramp", status: "sending",
                      sent_signature: "DeadSig", broadcast_at: 6.minutes.ago).tap(&:save!)
    assert ramp.reset_failed_send!
    assert ramp.cdp_created?
    assert_nil ramp.sent_signature
    assert_nil ramp.broadcast_at, "the dead attempt's broadcast anchor goes with it"

    sent = build_ramp(direction: "offramp", status: "sent", sent_signature: "GoodSig").tap(&:save!)
    assert_not sent.reset_failed_send!, "a confirmed send can never be reset"
    assert sent.sent?
  end

  # ── EVERY SEND WRITE IS CONDITIONAL ON THE ROW IT JUDGED ──────────────────
  #
  # Each test holds a STALE object: loaded before a rival moved the row. The
  # object's own attributes still pass the old in-memory guards, so only a
  # WHERE clause on the row itself can refuse the write.

  def stale_and_rival(**attrs)
    ramp = build_ramp(direction: "offramp", **attrs).tap(&:save!)
    [ramp, CdpRampTransaction.find(ramp.id)]
  end

  def assert_row(ramp, status:, signature:)
    row = CdpRampTransaction.find(ramp.id)
    assert_equal [status, signature], [row.status, row.sent_signature]
  end

  test "reset_failed_send! rewinds only the signature it was given, and reports a lost rewind" do
    stale, rival = stale_and_rival(status: "sending", sent_signature: "SigA", broadcast_at: 6.minutes.ago,
                                   last_valid_block_height: 1_000)
    assert rival.reset_failed_send!("SigA")
    assert rival.mark_sending!("SigB", last_valid_block_height: 2_000)

    assert_not stale.reset_failed_send!("SigA"), "SigA is no longer the row's send"
    assert_row stale, status: "sending", signature: "SigB"
    assert_equal "SigB", stale.sent_signature, "a lost write reloads the object"
    assert_equal 2_000, stale.last_valid_block_height

    assert_not rival.reset_failed_send!("SigA"), "naming the wrong signature rewinds nothing"
    assert_not rival.reset_failed_send!(nil)
    assert_row stale, status: "sending", signature: "SigB"
  end

  test "mark_sending! claims only a row that is still cdp_created: one of two stale claimants wins" do
    stale, rival = stale_and_rival(status: "cdp_created")

    assert rival.mark_sending!("SigA", last_valid_block_height: 1_000)
    assert_not stale.mark_sending!("SigB", last_valid_block_height: 2_000), "the row was claimed after this object loaded"
    assert_row stale, status: "sending", signature: "SigA"
    assert_equal 1_000, CdpRampTransaction.find(stale.id).last_valid_block_height
  end

  test "mark_sending! does not claim a row that reached a terminal state after it loaded" do
    stale, rival = stale_and_rival(status: "cdp_created")
    assert rival.mark_expired!

    assert_not stale.mark_sending!("SigLate")
    assert_row stale, status: "expired", signature: nil
  end

  test "mark_sent! records a landing only on the row that still names the signature it holds" do
    stale, rival = stale_and_rival(status: "sending", sent_signature: "SigA", broadcast_at: 6.minutes.ago)
    rival.reset_failed_send!("SigA")
    rival.mark_sending!("SigB")

    assert_not stale.mark_sent!("SigA")
    assert_row stale, status: "sending", signature: "SigB"

    stale_blank = CdpRampTransaction.find(stale.id)
    rival.reset_failed_send!("SigB")
    assert_not stale_blank.mark_sent!, "nor with no signature named: the object's own is the condition"
    assert_row stale, status: "cdp_created", signature: nil
  end

  test "rearm_after_failed_send! counts one failed landing once, and only for the signature given" do
    stale, rival = stale_and_rival(status: "sending", sent_signature: "SigA", broadcast_at: 6.minutes.ago)

    assert_equal :rearmed, rival.rearm_after_failed_send!("SigA")
    assert_not stale.rearm_after_failed_send!("SigA"), "the same landing is not counted twice"
    assert_equal 1, CdpRampTransaction.find(stale.id).failed_send_count

    rival.mark_sending!("SigB")
    assert_not CdpRampTransaction.find(stale.id).rearm_after_failed_send!("SigA"), "SigB did not fail"
    assert_row stale, status: "sending", signature: "SigB"
    assert_equal 1, CdpRampTransaction.find(stale.id).failed_send_count
  end

  # THE COUNT IN THE WHERE CLAUSE, ON ITS OWN. In the test above the stale
  # write is already refused by the status and the signature: the rival's
  # re-arm cleared both. Here they still match. The rival counts SigA's failed
  # landing and the row is then claimed again under the SAME signature (the
  # model allows it; a resent wire carries the signature it always had). The
  # stale object holds the status, the signature and a count of 0. Only the
  # count says its landing was already counted. Without the count condition
  # this write wins and one landing is counted twice, which ends a cash-out
  # one failure early.
  test "rearm_after_failed_send! is refused by the count alone when status and signature still match" do
    stale, rival = stale_and_rival(status: "sending", sent_signature: "SigA", broadcast_at: 6.minutes.ago)

    assert_equal :rearmed, rival.rearm_after_failed_send!("SigA")
    assert rival.mark_sending!("SigA")
    assert_row stale, status: "sending", signature: "SigA"
    assert_equal 0, stale.failed_send_count, "CONTROL: the stale object still holds the count it loaded"

    assert_not stale.rearm_after_failed_send!("SigA"), "the landing was counted once already"
    assert_row stale, status: "sending", signature: "SigA"
    assert_equal 1, CdpRampTransaction.find(stale.id).failed_send_count
  end

  # The same at the cap: a stale object must not end a row on a count it did
  # not read.
  test "rearm_after_failed_send! does not end a row from a stale count" do
    stale, rival = stale_and_rival(status: "sending", sent_signature: "SigA", broadcast_at: 6.minutes.ago,
                                   failed_send_count: CdpRampTransaction::MAX_FAILED_SENDS - 2)
    assert_equal :rearmed, rival.rearm_after_failed_send!("SigA")
    assert rival.mark_sending!("SigA")
    fresh = CdpRampTransaction.find(stale.id)

    assert_not stale.rearm_after_failed_send!("SigA")
    assert_row stale, status: "sending", signature: "SigA"
    assert_equal :exhausted, fresh.rearm_after_failed_send!("SigA"), "CONTROL: the object that read the row ends it"
  end

  # The poll's and the return page's transitions, on the same footing. The
  # dangerous one is a stale pre-CDP object writing cdp_created (or returned)
  # over a row whose transfer is already out: the next send job would build
  # a second transfer.
  test "mark_cdp_created! does not write cdp_created over a row a send has already claimed" do
    stale, rival = stale_and_rival(status: "returned")
    assert rival.mark_cdp_created!
    assert rival.mark_sending!("SigA")

    assert_not stale.mark_cdp_created!
    assert_row stale, status: "sending", signature: "SigA"
  end

  test "mark_returned! stamps the return on a stale object without moving a row that is further along" do
    stale, rival = stale_and_rival(status: "token_minted")
    rival.mark_cdp_created!
    rival.mark_sending!("SigA")

    assert stale.mark_returned!
    assert_row stale, status: "sending", signature: "SigA"
    assert CdpRampTransaction.find(stale.id).returned_at.present?, "the return itself is still recorded"

    first = CdpRampTransaction.find(stale.id).returned_at
    travel 1.minute do
      CdpRampTransaction.find(stale.id).mark_returned!
    end
    assert_equal first, CdpRampTransaction.find(stale.id).returned_at, "stamped once"
  end

  # THE STATUS IN THE STAMP'S WHERE CLAUSE. #mark_returned! makes two writes,
  # and the test above proves the second one's condition (a row further along
  # is not moved to `returned`). This is the first write's: the `returned_at`
  # stamp is conditional on the ROW not being terminal. A stale object that
  # still reads token_minted passes the method's own `terminal?` check, so
  # only the WHERE clause keeps it from stamping a return on a cash-out that
  # has already failed, succeeded or expired.
  %w[mark_failed! mark_success! mark_expired!].each do |terminal_write|
    test "mark_returned! does not stamp a return on a row that went terminal after it loaded (#{terminal_write})" do
      stale, rival = stale_and_rival(status: "token_minted")
      assert rival.public_send(terminal_write)
      terminal = rival.status
      assert stale.token_minted?, "CONTROL: the stale object still reads token_minted"

      stale.mark_returned!

      row = CdpRampTransaction.find(stale.id)
      assert_nil row.returned_at, "a return was stamped on a #{terminal} row"
      assert_equal terminal, row.status
    end
  end

  # The stamp's other condition, `returned_at: nil`, on its own: both objects
  # read the row before either stamped, so the stale object's own
  # `returned_at.blank?` check passes. Only the WHERE clause keeps the first
  # return's time.
  test "mark_returned! does not move a return time a rival stamped after it loaded" do
    stale, rival = stale_and_rival(status: "token_minted")
    assert rival.mark_returned!
    first = CdpRampTransaction.find(stale.id).returned_at
    assert_nil stale.returned_at, "CONTROL: the stale object still reads no return"

    travel 1.minute do
      stale.mark_returned!
    end

    assert_equal first, CdpRampTransaction.find(stale.id).returned_at
  end

  test "mark_token_minted! does not move a row that left initiated after it loaded" do
    stale, rival = stale_and_rival(status: "initiated")
    rival.mark_returned!

    assert_not stale.mark_token_minted!
    assert_row stale, status: "returned", signature: nil
  end

  test "a terminal write from a stale object does not replace the terminal state the row already reached" do
    { mark_failed!: "success", mark_expired!: "success", mark_success!: "failed" }.each do |late, reached|
      stale, rival = stale_and_rival(status: "sent", sent_signature: "Sig-#{late}")
      assert rival.public_send("mark_#{reached == 'success' ? 'success' : 'failed'}!")

      assert_not stale.public_send(late), late.to_s
      assert_row stale, status: reached, signature: "Sig-#{late}"
    end
  end

  # ── THE FAILED-SEND CAP (cap-cashout-failed-send-rearms) ──────────────────
  #
  # A Phantom cash-out wire names the HOUSE as fee payer, and a wire that
  # executes and FAILS still charges its fee payer. A player can build one that
  # passes the server's simulation and fails on landing (a Lighthouse clock
  # assertion), and every :failed verdict used to re-arm the row for another
  # house-signed wire, uncounted. The cap bounds how many of those one row pays.

  def failed_landing_ramp(failed_send_count: 0, signature: "FailedSig")
    build_ramp(direction: "offramp", status: "sending", sent_signature: signature,
               broadcast_at: 10.seconds.ago, failed_send_count: failed_send_count).tap(&:save!)
  end

  test "the cap is three failed sends per cash-out row" do
    assert_equal 3, CdpRampTransaction::MAX_FAILED_SENDS,
                 "Mr. McRitchie can move this; docs/CDP_RAMP_INTEGRATION.md §10 names the number"
  end

  test "a new row starts with no failed sends counted" do
    assert_equal 0, build_ramp(direction: "offramp").tap(&:save!).reload.failed_send_count
  end

  test "every failed send below the cap re-arms the row and is counted" do
    ramp = failed_landing_ramp

    (CdpRampTransaction::MAX_FAILED_SENDS - 1).times do |i|
      assert_equal :rearmed, ramp.rearm_after_failed_send!, "failed send #{i + 1} must still re-arm"
      ramp.reload
      assert ramp.cdp_created?
      assert_nil ramp.sent_signature
      assert_nil ramp.broadcast_at
      assert_equal i + 1, ramp.failed_send_count
      assert_not ramp.failed_sends_exhausted?

      # The next attempt claims and lands a failure of its own.
      assert ramp.mark_sending!("FailedSig#{i + 1}")
    end
  end

  test "the failed send that reaches the cap is refused and ends the row failed" do
    ramp = failed_landing_ramp(failed_send_count: CdpRampTransaction::MAX_FAILED_SENDS - 1)

    assert_equal :exhausted, ramp.rearm_after_failed_send!

    ramp.reload
    assert ramp.failed?, "the row must not re-arm for another house-paid wire"
    assert_equal CdpRampTransaction::MAX_FAILED_SENDS, ramp.failed_send_count
    assert ramp.failed_sends_exhausted?
    assert_equal "FailedSig", ramp.sent_signature, "the last dead signature stays on the row for forensics"
    assert_not ramp.mark_sending!("AnotherSig"), "a failed row can never be claimed again"
  end

  # Kills the `==` mutant: a row counted past the cap (because the cap was
  # lowered while it was live) must still be refused, not re-armed forever.
  test "a row already counted past the cap is refused, not re-armed" do
    ramp = failed_landing_ramp(failed_send_count: CdpRampTransaction::MAX_FAILED_SENDS + 1)

    assert_equal :exhausted, ramp.rearm_after_failed_send!
    assert ramp.reload.failed?
  end

  test "rearm_after_failed_send! touches only a row that is sending" do
    %w[cdp_created sent success].each do |status|
      ramp = build_ramp(direction: "offramp", status: status, sent_signature: "Sig#{status}").tap(&:save!)
      assert_not ramp.rearm_after_failed_send!, status
      ramp.reload
      assert_equal status, ramp.status
      assert_equal 0, ramp.failed_send_count, "#{status}: nothing to count"
    end
  end

  # A send that never landed never executed, so it charged the house nothing —
  # and it is the legitimate retry (the browser never broadcast). Uncounted.
  test "the never-landed rewind does not count against the cap" do
    ramp = failed_landing_ramp
    assert ramp.reset_failed_send!
    assert_equal 0, ramp.reload.failed_send_count
  end

  test "a row CDP failed is not an exhausted one" do
    ramp = build_ramp(direction: "offramp", status: "failed").tap(&:save!)
    assert_not ramp.failed_sends_exhausted?
  end

  # THE VERDICT THAT DECIDES A REWIND — and a wrong rewind sends a player's
  # USDC twice. Shared by Cdp::OfframpSendJob#verify_pending_send and
  # Cdp::OfframpSendsController#cosign, so it is pinned here once.

  CEILING = 1_000

  def sending_ramp(broadcast_at:, ceiling: CEILING)
    ramp = CdpRampTransaction.create!(
      user: users(:jordan), direction: "offramp", wallet_mode: "web3",
      wallet_address: Solana::Keypair.generate.address, status: "cdp_created",
      to_address: Solana::Keypair.generate.address,
      sell_amount_value: BigDecimal("19"), sell_amount_currency: "USDC",
      cashout_deadline_at: 25.minutes.from_now
    )
    ramp.mark_sending!("SigUnderTest", last_valid_block_height: ceiling)
    ramp.update!(broadcast_at: broadcast_at)
    ramp
  end

  ERR = { "InstructionError" => [2, { "Custom" => 1 }] }.freeze
  PAST_FLOOR = CdpRampTransaction::BLOCKHASH_LAPSE + 10.seconds

  # THE VERDICT TABLE (send-verdict-needs-confirmed). Every row is one state
  # the chain can show for a recorded send, with the only answer that is safe.
  test "the verdict table: a status counts only at confirmed or finalized" do
    ramp = sending_ramp(broadcast_at: PAST_FLOOR.ago)

    [
      [{ "err" => nil, "confirmationStatus" => "confirmed" }, :landed],
      [{ "err" => nil, "confirmationStatus" => "finalized" }, :landed],
      [{ "err" => nil, "confirmationStatus" => "processed" }, :ambiguous],
      [{ "err" => ERR, "confirmationStatus" => "confirmed" }, :failed],
      [{ "err" => ERR, "confirmationStatus" => "finalized" }, :failed],
      [{ "err" => ERR, "confirmationStatus" => "processed" }, :ambiguous],
      [{ "err" => ERR }, :ambiguous],
      [{ "err" => ERR, "confirmationStatus" => nil }, :ambiguous]
    ].each do |status, expected|
      # The height is past the ceiling in every row: a present status is never
      # overruled by it, in either direction.
      assert_equal expected, ramp.send_verdict(status, block_height: CEILING + 500), status.inspect
      assert_equal expected, ramp.send_verdict(status), status.inspect
    end
  end

  test "REGRESSION: an error seen only at processed is not failed, whatever the age or the height" do
    status = { "err" => ERR, "confirmationStatus" => "processed" }

    [1.minute, 1.hour].each do |age|
      ramp = sending_ramp(broadcast_at: age.ago)
      assert_equal :ambiguous, ramp.send_verdict(status, block_height: CEILING + 500),
                   "an error at processed can be dropped with its fork, and the transfer can still land: " \
                   "calling it failed re-arms the cash-out and the player's USDC goes out twice"
    end
  end

  test "the verdict table: no status is never_landed only past the floor AND past the last valid height" do
    inside = sending_ramp(broadcast_at: 30.seconds.ago)
    past = sending_ramp(broadcast_at: PAST_FLOOR.ago)

    # Inside the window: never dead, whatever the height reads.
    assert_equal :ambiguous, inside.send_verdict(nil)
    assert_equal :ambiguous, inside.send_verdict(nil, block_height: CEILING + 500),
                 "the five-minute floor still holds when the height is past the ceiling"

    # Past the floor: the wall clock alone proves nothing.
    assert_equal :ambiguous, past.send_verdict(nil),
                 "five minutes of silence is a guess about block production, not proof the blockhash is dead"
    # Height unreadable.
    assert_equal :ambiguous, past.send_verdict(nil, block_height: nil)
    # Height at or below the ceiling: the wire can still land.
    assert_equal :ambiguous, past.send_verdict(nil, block_height: CEILING - 1)
    assert_equal :ambiguous, past.send_verdict(nil, block_height: CEILING)
    # Past it: dead.
    assert_equal :never_landed, past.send_verdict(nil, block_height: CEILING + 1)
  end

  test "the verdict table: a send with no recorded ceiling is never dead by absence" do
    ramp = sending_ramp(broadcast_at: 1.hour.ago, ceiling: nil)

    assert_nil ramp.last_valid_block_height
    assert_equal :ambiguous, ramp.send_verdict(nil, block_height: 9_999_999)
  end

  test "send_verdict is ambiguous with no broadcast anchor at all" do
    ramp = sending_ramp(broadcast_at: 1.hour.ago)
    ramp.update!(broadcast_at: nil)

    assert_equal :ambiguous, ramp.send_verdict(nil, block_height: CEILING + 500),
                 "no anchor cannot prove deadness, so it must never read as verified-dead"
  end

  # ── #chain_send_verdict: the same table, with the chain read in order ────

  test "chain_send_verdict reads the finalized height BEFORE it reads the status again" do
    ramp = sending_ramp(broadcast_at: PAST_FLOOR.ago)
    order = []
    client = FakeSolanaClient.new({}, block_height: CEILING + 1)
    client.define_singleton_method(:get_block_height) { |commitment: "confirmed"| order << [:height, commitment]; CEILING + 1 }

    verdict = ramp.chain_send_verdict(nil, client: client) { order << :status; nil }

    assert_equal :never_landed, verdict
    assert_equal [[:height, "finalized"], :status], order,
                 "the height must be finalized first, so a landing at or below it is visible to the read that follows"
  end

  test "chain_send_verdict: a landing seen by the second read wins over the height" do
    ramp = sending_ramp(broadcast_at: PAST_FLOOR.ago)
    client = FakeSolanaClient.new({}, block_height: CEILING + 1)

    landed = { "err" => nil, "confirmationStatus" => "finalized" }
    assert_equal :landed, ramp.chain_send_verdict(nil, client: client) { landed }
    assert_equal :ambiguous, ramp.chain_send_verdict(nil, client: client) { { "err" => nil, "confirmationStatus" => "processed" } }
  end

  test "chain_send_verdict: an unreadable height, or a second read that fails, is ambiguous" do
    ramp = sending_ramp(broadcast_at: PAST_FLOOR.ago)
    rereads = 0

    unreadable = FakeSolanaClient.new({}) # get_block_height raises
    assert_equal :ambiguous, ramp.chain_send_verdict(nil, client: unreadable) { rereads += 1; nil }
    assert_equal 0, rereads, "with no height there is nothing to prove, so the status is not read again"

    readable = FakeSolanaClient.new({}, block_height: CEILING + 1)
    assert_equal :ambiguous, ramp.chain_send_verdict(nil, client: readable) { raise Net::ReadTimeout, "t" }
    assert_equal :ambiguous, ramp.chain_send_verdict(nil, client: readable) { raise OnchainSendVerdict::Unread }
    assert ramp.reload.sending?
  end

  test "chain_send_verdict: inside the floor nothing is proved and nothing is read twice" do
    ramp = sending_ramp(broadcast_at: 30.seconds.ago)
    client = FakeSolanaClient.new({}, block_height: CEILING + 1)

    assert_equal :ambiguous, ramp.chain_send_verdict(nil, client: client) { flunk "no second read inside the floor" }
    assert_empty client.block_height_calls
  end

  test "chain_send_verdict gives a send with no ceiling one, and does not call it dead on that read" do
    ramp = sending_ramp(broadcast_at: 1.hour.ago, ceiling: nil)
    client = FakeSolanaClient.new({}, block_height: 5_000)

    assert_equal :ambiguous, ramp.chain_send_verdict(nil, client: client) { flunk "no proof on the read that records the ceiling" }
    expected = 5_000 + OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS + OnchainSendVerdict::BLOCKHASH_CEILING_MARGIN
    assert_equal expected, ramp.reload.last_valid_block_height
    # The ceiling is read at confirmed; the proof that follows reads finalized,
    # which is below a ceiling made from the same chain a moment before.
    assert_equal %w[confirmed finalized], client.block_height_calls

    # A later read, with the finalized height past that ceiling, is the proof.
    later = FakeSolanaClient.new({}, block_height: expected + 1)
    assert_equal :never_landed, ramp.chain_send_verdict(nil, client: later) { nil }
  end

  test "a ceiling belongs to one send: the claim writes it and every rewind clears it" do
    ramp = sending_ramp(broadcast_at: 1.minute.ago)
    assert_equal CEILING, ramp.last_valid_block_height

    ramp.reset_failed_send!
    assert_nil ramp.reload.last_valid_block_height

    ramp.mark_sending!("SecondSig", last_valid_block_height: 2_000)
    assert_equal :rearmed, ramp.rearm_after_failed_send!
    assert_nil ramp.reload.last_valid_block_height

    # A claim that brings no ceiling leaves none behind from the wire before it.
    ramp.mark_sending!("ThirdSig")
    assert_nil ramp.reload.last_valid_block_height
  end

  test "record_send_ceiling! attaches only to the send the row still names" do
    ramp = sending_ramp(broadcast_at: 1.minute.ago, ceiling: nil)
    stale = CdpRampTransaction.find(ramp.id)

    ramp.reset_failed_send!
    ramp.mark_sending!("NewerSig")

    assert_not stale.record_send_ceiling!(777), "a ceiling read for an older wire must not attach to a newer one"
    assert_nil ramp.reload.last_valid_block_height
    assert ramp.record_send_ceiling!(888)
    assert_not ramp.record_send_ceiling!(999), "a recorded ceiling is never moved"
    assert_equal 888, ramp.reload.last_valid_block_height
  end
end

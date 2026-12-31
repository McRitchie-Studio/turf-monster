require "test_helper"

# [unit] Usernames::Rename against a stubbed RPC: the relay, the confirmation
# states, the finalize, and the sweep that needs no browser.
class Usernames::RenameTest < ActiveSupport::TestCase
  include RenameWires
  include ActiveSupport::Testing::TimeHelpers

  NAME = "relayedname".freeze

  setup do
    @client = RelayStubClient.new
    @service = Usernames::Rename.new(client: @client)
    @user, @wallet = wallet_user
    @was = @user.username
  end

  def prepare(name = NAME, user: @user)
    @service.prepare!(user: user, username: name)
  end

  def base64(signed_base58)
    Base64.strict_encode64(Solana::Keypair.decode_base58(signed_base58))
  end

  # ── prepare ──────────────────────────────────────────────────────────────

  test "prepare records the wire, the name and the signature it will carry" do
    row = prepare

    assert_equal "set_username", row.tx_type
    assert_equal "pending", row.status
    assert_equal @user, row.target
    assert_equal @wallet.to_base58, row.initiator_address
    assert_equal NAME, row.parsed_metadata["username"]
    assert_equal Solana::SignedRelay.built_signature(row.serialized_tx), row.parsed_metadata["signature"]
    assert_nil row.tx_signature, "the claim stamps it, not the build"
  end

  test "a rename is not an operator's to cosign: it stays out of the treasury queue" do
    row = prepare

    refute_includes PendingTransaction.operator_queue, row
    refute_includes PendingTransaction.awaiting_signature, row
    assert_includes PendingTransaction.pending, row
  end

  test "prepare refuses while an earlier rename is still in flight" do
    first = prepare
    @service.relay!(first, user: @user, signed_wire: wallet_sign(first.serialized_tx, @wallet))

    error = assert_raises(Usernames::Rename::Busy) { prepare("secondname") }
    assert_equal Usernames::Rename::MESSAGES[:in_flight], error.message
  end

  # ── relay ────────────────────────────────────────────────────────────────

  test "relay verifies, simulates, claims, then sends, in that order" do
    row = prepare
    outcome = @service.relay!(row, user: @user, signed_wire: wallet_sign(row.serialized_tx, @wallet))

    assert_equal :pending, outcome.state
    assert_equal row.parsed_metadata["signature"], outcome.signature
    assert_equal %i[simulate_transaction send_transaction], @client.calls.map(&:first).last(2)
    assert_equal [base64(wallet_sign(row.serialized_tx, @wallet))], @client.sent

    row.reload
    assert_equal "submitted", row.status
    assert_equal outcome.signature, row.tx_signature
    assert row.broadcast_at.present?, "the blockhash window is measured from here"
    assert_equal @was, @user.reload.username, "a send is not a rename"
  end

  test "a second relay of the same wire sends nothing" do
    row = prepare
    signed = wallet_sign(row.serialized_tx, @wallet)
    @service.relay!(row, user: @user, signed_wire: signed)
    again = @service.relay!(row.reload, user: @user, signed_wire: signed)

    assert_equal :pending, again.state
    assert_equal 1, @client.count(:send_transaction)
  end

  test "a signature the chain already processed is accepted, and the row keeps its claim" do
    @client.send_answer = Solana::Client::RpcError.new("This transaction has already been processed")
    row = prepare
    outcome = @service.relay!(row, user: @user, signed_wire: wallet_sign(row.serialized_tx, @wallet))

    assert_equal :pending, outcome.state
    assert_equal "submitted", row.reload.status
  end

  test "a wire that is not this rename is refused before any RPC call" do
    row = prepare
    other_row = prepare("othername", user: (other = wallet_user).first)
    theirs = wallet_sign(other_row.serialized_tx, other.last)

    error = assert_raises(Usernames::Rename::Refused) { @service.relay!(row, user: @user, signed_wire: theirs) }
    assert_equal Usernames::Rename::MESSAGES[:refused], error.message, "the reason stays in the log"
    assert_equal 0, @client.count(:simulate_transaction)
    assert_equal 0, @client.count(:send_transaction)
    assert_equal "pending", row.reload.status
  end

  test "an unsigned wire is refused: the server does not sign for the wallet" do
    row = prepare
    unsigned = Solana::Keypair.encode_base58(Base64.strict_decode64(row.serialized_tx))

    assert_raises(Usernames::Rename::Refused) { @service.relay!(row, user: @user, signed_wire: unsigned) }
    assert_equal 0, @client.count(:send_transaction)
  end

  test "another user cannot relay this user's rename" do
    row = prepare
    stranger, = wallet_user

    assert_raises(Usernames::Rename::Refused) do
      @service.relay!(row, user: stranger, signed_wire: wallet_sign(row.serialized_tx, @wallet))
    end
    assert_equal 0, @client.count(:send_transaction)
  end

  test "a refused simulation closes the row and sends nothing" do
    @client.simulation = { "err" => { "InstructionError" => [2, { "Custom" => 6012 }] }, "logs" => [] }
    row = prepare
    outcome = @service.relay!(row, user: @user, signed_wire: wallet_sign(row.serialized_tx, @wallet))

    assert_equal :failed, outcome.state
    assert_equal "failed", row.reload.status
    assert_equal 0, @client.count(:send_transaction)
    assert prepare("nextname"), "provably unsent, so the user may rename again at once"
  end

  test "a simulation that cannot run decides nothing: the same wire can be relayed again" do
    row = prepare
    signed = wallet_sign(row.serialized_tx, @wallet)

    @client.simulation = Net::ReadTimeout.new
    assert_raises(Usernames::Rename::Busy) { @service.relay!(row, user: @user, signed_wire: signed) }
    assert_equal "pending", row.reload.status
    assert_equal 0, @client.count(:send_transaction)

    @client.simulation = { "err" => nil }
    assert_equal :pending, @service.relay!(row, user: @user, signed_wire: signed).state
    assert_equal 1, @client.count(:send_transaction)
  end

  test "a send that times out keeps the claim: the wire may be on its way" do
    @client.send_answer = Net::ReadTimeout.new
    row = prepare
    outcome = @service.relay!(row, user: @user, signed_wire: wallet_sign(row.serialized_tx, @wallet))

    assert_equal :pending, outcome.state
    assert_equal "submitted", row.reload.status
    assert_equal row.parsed_metadata["signature"], row.tx_signature
  end

  # ── the wallet broadcast it ──────────────────────────────────────────────

  test "a wallet that sent the rename itself is recorded as in flight, and nothing is sent" do
    row = prepare
    outcome = @service.report_wallet_broadcast!(row, user: @user, signature: row.parsed_metadata["signature"])

    assert_equal :pending, outcome.state
    assert_equal "submitted", row.reload.status
    assert_equal 0, @client.count(:send_transaction)
  end

  test "a wallet cannot report some other signature as this rename" do
    row = prepare
    foreign = Solana::Keypair.encode_base58(SecureRandom.random_bytes(64))

    assert_raises(Usernames::Rename::Refused) { @service.report_wallet_broadcast!(row, user: @user, signature: foreign) }
    assert_equal "pending", row.reload.status
  end

  # ── status: the three terminal states ────────────────────────────────────

  def relayed
    row = prepare
    @service.relay!(row, user: @user, signed_wire: wallet_sign(row.serialized_tx, @wallet))
    row.reload
  end

  test "status: confirmed once the chain confirms, and it does not write the name" do
    row = relayed
    assert_equal :pending, @service.status(row).state

    @client.status = RelayStubClient::CONFIRMED
    assert_equal :confirmed, @service.status(row).state
    assert_equal "submitted", row.reload.status
    assert_equal @was, @user.reload.username
  end

  test "status: failed when the transaction landed with an error" do
    row = relayed
    @client.status = RelayStubClient::FAILED

    assert_equal :failed, @service.status(row).state
    assert_equal "failed", row.reload.status
  end

  # The chain's block height at the build, and the ceiling #prepare! records
  # from it: the height the rename's blockhash can no longer land past.
  BUILD_HEIGHT = 500
  CEILING = BUILD_HEIGHT + OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS + OnchainSendVerdict::BLOCKHASH_CEILING_MARGIN

  test "prepare records a ceiling on the block height the rename can land in" do
    @client.block_height = BUILD_HEIGHT
    assert_equal CEILING, prepare.last_valid_block_height

    @client.block_height = nil
    other, = wallet_user
    assert_nil prepare("noheight", user: other).last_valid_block_height, "an unread height records nothing"
  end

  test "status: an error seen only at processed closes nothing" do
    @client.block_height = BUILD_HEIGHT
    row = relayed
    @client.status = RelayStubClient::FAILED.merge("confirmationStatus" => "processed")
    @client.block_height = CEILING + 10_000

    travel_to 1.hour.from_now do
      assert_equal :pending, @service.status(row).state
      assert_equal "submitted", row.reload.status, "the error is on a block that can still be dropped"
      assert_raises(Usernames::Rename::Busy) { prepare("secondname") }
    end
  end

  test "status: expired only once the chain is past the last valid block height, and only on an answered read" do
    @client.block_height = BUILD_HEIGHT
    row = relayed
    assert_equal :pending, @service.status(row).state, "absent inside the window is in flight"

    @client.block_height = CEILING + 1
    assert_equal :pending, @service.status(row).state, "past the height but inside the five-minute floor"

    travel_to 6.minutes.from_now do
      @client.status = Net::ReadTimeout.new
      assert_equal :pending, @service.status(row).state, "a failed read must never expire a rename"
      assert_equal "submitted", row.reload.status

      @client.status = nil
      # Six minutes of silence is not the proof: height unread, then AT the ceiling.
      [nil, CEILING].each do |height|
        @client.block_height = height
        assert_equal :pending, @service.status(row).state, "block height #{height.inspect}"
        assert_equal "submitted", row.reload.status
      end

      @client.block_height = CEILING + 1
      assert_equal :expired, @service.status(row).state
      assert_equal "expired", row.reload.status
    end
  end

  # The verdict carries the status it was judged on. The first read is absent,
  # the chain is past the ceiling, and the SECOND read shows the rename failed
  # at finalized: the error logged is that read's. It was read off the first
  # (nil) status and raised.
  test "status: a failure seen only on the second status read closes the rename as failed, with no raise" do
    @client.block_height = BUILD_HEIGHT
    row = relayed
    @client.block_height = CEILING + 1

    travel_to 6.minutes.from_now do
      @client.status_from_second_read(RelayStubClient::FAILED.merge("confirmationStatus" => "finalized"))

      outcome = assert_nothing_raised { @service.status(row) }
      assert_equal :failed, outcome.state
      assert_equal "failed", row.reload.status
    end
  end

  test "the sweep closes a rename whose failure shows only on the second status read" do
    @client.block_height = BUILD_HEIGHT
    row = relayed
    @client.block_height = CEILING + 1

    travel_to 6.minutes.from_now do
      @client.status_from_second_read(RelayStubClient::FAILED.merge("confirmationStatus" => "finalized"))

      Usernames::Rename.sweep(client: @client)
      assert_equal "failed", row.reload.status
    end
  end

  test "status: a rename nobody reported expires from its build time, on the same proof" do
    @client.block_height = BUILD_HEIGHT
    row = prepare
    assert_equal :pending, @service.status(row).state

    travel_to 6.minutes.from_now do
      assert_equal :pending, @service.status(row).state, "the wallet may have sent it; the chain is not past its height"
      assert_equal "pending", row.reload.status

      @client.block_height = CEILING + 1
      assert_equal :expired, @service.status(row).state
    end
  end

  test "status: a rename built with no readable height is given a ceiling later, and is not expired by that read" do
    row = relayed
    assert_nil row.last_valid_block_height

    travel_to 6.minutes.from_now do
      @client.block_height = 9_000
      assert_equal :pending, @service.status(row).state
      late = 9_000 + OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS + OnchainSendVerdict::BLOCKHASH_CEILING_MARGIN
      assert_equal late, row.reload.last_valid_block_height

      @client.block_height = late + 1
      assert_equal :expired, @service.status(row).state
    end
  end

  # ── finalize ─────────────────────────────────────────────────────────────

  test "finalize verifies what landed and writes the name, once" do
    row = relayed
    @client.status = RelayStubClient::CONFIRMED
    @client.transaction = landed_transaction(base64(wallet_sign(row.serialized_tx, @wallet)))

    outcome = @service.finalize!(row)

    assert outcome.confirmed?
    assert_equal NAME, @user.reload.username
    assert_equal "confirmed", row.reload.status
    assert_equal outcome.signature, row.tx_signature

    assert @service.finalize!(row).confirmed?, "a replay answers the same"
    assert_equal 1, @client.count(:get_transaction), "and does not ask the chain again"
  end

  test "finalize waits when the status is ahead of the transaction index" do
    row = relayed
    @client.status = RelayStubClient::CONFIRMED
    @client.transaction = nil

    assert_equal :pending, @service.finalize!(row).state
    assert_equal "submitted", row.reload.status
    assert_equal @was, @user.reload.username
  end

  test "finalize refuses a landed transaction that renamed to something else" do
    # The gap the older confirm had: it checked the discriminator, the signer
    # and the account, and not the name. A set_username for one name stood as
    # proof of a rename to another.
    row = relayed
    elsewhere = Solana::Vault.new(client: @client).build_set_username(@wallet.to_base58, "smuggled")[:serialized_tx]
    @client.status = RelayStubClient::CONFIRMED
    @client.transaction = landed_transaction(elsewhere)

    assert_equal :failed, @service.finalize!(row).state
    assert_equal @was, @user.reload.username
  end

  test "finalize does not write a name for a wallet the user no longer holds" do
    row = relayed
    @client.status = RelayStubClient::CONFIRMED
    @user.update_columns(web3_solana_address: Solana::Keypair.generate.to_base58)

    assert_equal :failed, @service.finalize!(row).state
    assert_equal @was, @user.reload.username
  end

  test "an older rename finalized late does not write over a newer one" do
    older = prepare("oldername")
    @client.status = RelayStubClient::CONFIRMED
    newer = prepare("newername")

    assert @service.finalize!(newer).confirmed?
    assert @service.finalize!(older).confirmed?
    assert_equal "newername", @user.reload.username
  end

  # ── one name, two accounts ───────────────────────────────────────────────
  #
  # The program does not hold names unique; the database does. Two renames to
  # one name would both land on chain and only one could be saved.

  test "a name another account has sent a rename for cannot be asked for or relayed" do
    rival, rival_wallet = wallet_user
    mine = prepare
    theirs = prepare(NAME, user: rival)
    @service.relay!(theirs, user: rival, signed_wire: wallet_sign(theirs.serialized_tx, rival_wallet))
    sends = @client.count(:send_transaction)

    error = assert_raises(Usernames::Rename::Refused) do
      @service.relay!(mine, user: @user, signed_wire: wallet_sign(mine.serialized_tx, @wallet))
    end
    assert_match(/claiming that username right now/, error.message)
    assert_equal sends, @client.count(:send_transaction), "the second wire for the name is never sent"

    assert_raises(Usernames::Rename::Refused) { prepare(NAME.upcase) }
    assert_equal "pending", mine.reload.status
  end

  test "a rename that was built and never signed holds no name" do
    rival, = wallet_user
    prepare(NAME, user: rival)

    assert_nothing_raised { prepare }
  end

  test "a landed rename whose name was taken meanwhile is failed and reported, not retried for ever" do
    row = prepare
    User.create!(email: "taker@mcritchie.studio").update_columns(username: NAME)
    @client.status = RelayStubClient::CONFIRMED
    reported = []

    result = Usernames::Rename.stub(:report, ->(error, reported_row) { reported << [error.message, reported_row] }) do
      @service.finalize!(row)
    end

    assert_equal :failed, result.state
    assert_match(/taken while your rename confirmed/, result.message)
    assert_equal @was, @user.reload.username
    assert_equal "failed", row.reload.status
    assert_equal 1, reported.length
    assert_match(/landed on chain but the name could not be saved/, reported.first.first)

    assert_equal 0, Usernames::Rename.sweep(client: @client).values.sum, "a closed row is not swept again"
  end

  # ── the sweep: no browser needed ─────────────────────────────────────────

  test "the sweep finalizes a rename the wallet sent after the tab closed" do
    # Solflare or Backpack broadcast it; nothing was ever reported back. The
    # row is still `pending` and names its transaction from build time.
    row = prepare
    @client.status = RelayStubClient::CONFIRMED
    @client.transaction = landed_transaction(base64(wallet_sign(row.serialized_tx, @wallet)))

    counts = Usernames::Rename.sweep(client: @client)

    assert_equal 1, counts[:confirmed]
    assert_equal NAME, @user.reload.username
    assert_equal "confirmed", row.reload.status
    assert_equal row.parsed_metadata["signature"], row.tx_signature
  end

  test "the sweep finalizes a relayed rename whose browser never polled" do
    row = relayed
    @client.status = RelayStubClient::CONFIRMED

    Usernames::Rename.sweep(client: @client)

    assert_equal NAME, @user.reload.username
    assert_equal "confirmed", row.reload.status
  end

  test "the sweep pays no seed bonus and signs nothing" do
    row = relayed
    @client.status = RelayStubClient::CONFIRMED

    Usernames::Rename.sweep(client: @client)

    assert_nil @user.reload.username_changed_at, "the bonus stays owed to the user's own next request"
    assert_equal 1, @client.count(:send_transaction), "only the relay's own send"
    assert_equal "confirmed", row.reload.status
  end

  test "the sweep makes no RPC call when no rename is open" do
    row = relayed
    @client.status = RelayStubClient::FAILED
    Usernames::Rename.sweep(client: @client)
    before = @client.calls.length

    assert_equal({}, Usernames::Rename.sweep(client: @client).to_h)
    assert_equal before, @client.calls.length
    assert_equal "failed", row.reload.status
  end

  # THE SWEEP HOLDS THE SAME RULE. It runs with no user watching, so a wrong
  # "expired" here frees the user to rename again while the first can land.
  test "the sweep expires nothing on the clock, on an error at processed, or on an unread height" do
    @client.block_height = BUILD_HEIGHT
    row = relayed

    travel_to 10.minutes.from_now do
      could_still_land = [
        [nil, nil, "absent, height unread"],
        [nil, CEILING, "absent, height at the ceiling"],
        [RelayStubClient::FAILED.merge("confirmationStatus" => "processed"), CEILING + 1, "an error at processed"],
        [{ "err" => nil, "confirmationStatus" => "processed" }, CEILING + 1, "seen at processed"]
      ]
      could_still_land.each do |status, height, label|
        @client.status = status
        @client.block_height = height

        counts = Usernames::Rename.sweep(client: @client)

        assert_equal 1, counts[:pending], label
        assert_equal "submitted", row.reload.status, label
      end

      @client.status = nil
      @client.block_height = CEILING + 1
      assert_equal 1, Usernames::Rename.sweep(client: @client)[:expired]
      assert_equal "expired", row.reload.status
      assert_equal @was, @user.reload.username
    end
  end

  test "the sweep closes a rename whose error is final" do
    row = relayed
    @client.status = RelayStubClient::FAILED

    assert_equal 1, Usernames::Rename.sweep(client: @client)[:failed]
    assert_equal "failed", row.reload.status
  end

  test "the sweep closes a rename it could not settle in a day, and says so" do
    row = relayed
    @client.status = Net::ReadTimeout.new

    travel_to 25.hours.from_now do
      assert_difference -> { ErrorLog.count }, 1 do
        assert_equal 1, Usernames::Rename.sweep(client: @client)[:failed]
      end
    end
    assert_equal "failed", row.reload.status
  end

  test "one row's fault does not stop the sweep" do
    broken = relayed
    broken.update_columns(metadata: "{not json")
    @client.status = RelayStubClient::CONFIRMED
    other, wallet = wallet_user
    good = @service.prepare!(user: other, username: "goodname")
    @client.transaction = landed_transaction(base64(wallet_sign(good.serialized_tx, wallet)))

    counts = Usernames::Rename.sweep(client: @client)

    assert_equal 1, counts[:error]
    assert_equal "goodname", other.reload.username
  end
end

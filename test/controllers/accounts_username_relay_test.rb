require "test_helper"
require "minitest/mock"

# [integration] The self-custody rename over HTTP: the server sends the
# wallet-signed wire and reads its fate, and each endpoint refuses anything
# that is not the signed-in user's own rename.
class AccountsUsernameRelayTest < ActionDispatch::IntegrationTest
  include RenameWires

  NAME = "httprelayed".freeze

  setup do
    @client = RelayStubClient.new
    @user, @wallet = wallet_user
    @was = @user.username
    log_in_as @user
  end

  def on_chain(&block)
    Solana::Config.stub(:client, @client, &block)
  end

  # POST update_username; returns [token, the built wire].
  def start_rename(name = NAME)
    post update_username_account_path, params: { value: name }, as: :json
    assert_response :success, response.body
    body = response.parsed_body
    assert_equal "needs_step", body["status"]
    [body["token"], body["challenge"]]
  end

  def relay(token, wire)
    post relay_username_account_path, params: { token: token, signed_tx: wire }, as: :json
  end

  test "the whole rename: prepare, relay, status, finalize, with no RPC URL in any answer" do
    on_chain do
      token, built = start_rename
      row = Usernames::Rename.rows_for(@user).sole
      assert_equal built, row.serialized_tx

      relay(token, wallet_sign(built, @wallet))
      assert_response :success, response.body
      assert_equal "pending", response.parsed_body["state"]
      assert_equal row.parsed_metadata["signature"], response.parsed_body["signature"]
      assert_equal 1, @client.count(:send_transaction), "the SERVER broadcast it"

      post username_status_account_path, params: { token: token }, as: :json
      assert_equal "pending", response.parsed_body["state"]

      @client.status = RelayStubClient::CONFIRMED
      post username_status_account_path, params: { token: token }, as: :json
      assert_equal "confirmed", response.parsed_body["state"]
      assert_equal @was, @user.reload.username, "the poll reports; the finalize writes"

      post confirm_username_account_path, params: { token: token, proof: row.parsed_metadata["signature"] }, as: :json
      assert_response :success, response.body
      assert_equal "saved", response.parsed_body["status"]
      assert_equal NAME, @user.reload.username
      assert_equal "confirmed", row.reload.status
    end
  end

  test "the finalize takes the transaction from the server's record, not from `proof`" do
    on_chain do
      token, built = start_rename
      relay(token, wallet_sign(built, @wallet))
      @client.status = RelayStubClient::CONFIRMED

      post confirm_username_account_path, params: { token: token, proof: "SomeOtherLandedSignature" }, as: :json

      assert_response :success, response.body
      row = Usernames::Rename.rows_for(@user).sole
      assert_equal row.parsed_metadata["signature"], row.tx_signature
      refute_includes @client.calls, [:get_transaction, "SomeOtherLandedSignature"]
    end
  end

  test "the finalize refuses until the rename has landed" do
    on_chain do
      token, built = start_rename
      relay(token, wallet_sign(built, @wallet))

      post confirm_username_account_path, params: { token: token }, as: :json

      assert_response :unprocessable_entity
      assert_equal "pending", response.parsed_body["state"]
      assert_equal @was, @user.reload.username
    end
  end

  test "a wallet that broadcast the rename itself reports its signature and is tracked" do
    on_chain do
      token, = start_rename
      row = Usernames::Rename.rows_for(@user).sole

      post relay_username_account_path, params: { token: token, signature: row.parsed_metadata["signature"] }, as: :json

      assert_response :success, response.body
      assert_equal "submitted", row.reload.status
      assert_equal 0, @client.count(:send_transaction)
    end
  end

  # ── refusals ─────────────────────────────────────────────────────────────

  test "refuses a transaction that is not the expected instruction for this user" do
    on_chain do
      token, built = start_rename
      other = Solana::Keypair.generate
      theirs = Solana::Vault.new(client: @client).build_set_username(other.to_base58, NAME)[:serialized_tx]

      relay(token, wallet_sign(theirs, other))

      assert_response :unprocessable_entity
      body = response.parsed_body
      assert_equal "refused", body["state"]
      assert_equal Usernames::Rename::MESSAGES[:refused], body["message"]
      refute_match(/signer_set|mismatch|slot/, response.body, "the check that tripped is not the client's to know")
      assert_equal 0, @client.count(:send_transaction)

      # An extra instruction beside the real one, signed by the wallet alone.
      padded = signed_wire(payer: @wallet, wallet: nil, blockhash: Solana::WireMessage.parse_base64(built).recent_blockhash_base58) do |tx|
        ix = Solana::WireMessage.parse_base64(built).instructions.last
        tx.add_instruction(program_id: ix[:program_id], data: ix[:data],
                           accounts: ix[:accounts].map { |k| { pubkey: k, is_signer: k == @wallet.public_key_bytes.b, is_writable: true } })
      end
      relay(token, padded)
      assert_response :unprocessable_entity
      assert_equal 0, @client.count(:send_transaction)
    end
  end

  test "refuses an unsigned wire and a wallet-reported signature that is not this rename's" do
    on_chain do
      token, built = start_rename

      post relay_username_account_path, params: { token: token, signed_tx: built, encoding: "base64" }, as: :json
      assert_response :unprocessable_entity

      post relay_username_account_path, params: { token: token, signature: "NotThisRename" }, as: :json
      assert_response :unprocessable_entity

      post relay_username_account_path, params: { token: token }, as: :json
      assert_response :unprocessable_entity
      assert_equal 0, @client.count(:send_transaction)
    end
  end

  test "refuses another user's token on every endpoint" do
    on_chain do
      token, built = start_rename
      signed = wallet_sign(built, @wallet)

      stranger, = wallet_user
      log_in_as stranger

      relay(token, signed)
      assert_response :unprocessable_entity
      post username_status_account_path, params: { token: token }, as: :json
      assert_response :unprocessable_entity
      post confirm_username_account_path, params: { token: token }, as: :json
      assert_response :unprocessable_entity

      assert_equal 0, @client.count(:send_transaction)
      assert_equal 0, @client.count(:confirm_transaction)
    end
  end

  test "refuses a forged or expired token" do
    on_chain do
      relay("forged-token", "anything")
      assert_response :unprocessable_entity
      assert_equal "expired", response.parsed_body["state"]

      post username_status_account_path, params: { token: "forged-token" }, as: :json
      assert_response :unprocessable_entity
    end
  end

  test "a signed-out request reaches neither the relay nor the status" do
    token = nil
    on_chain { token, = start_rename }
    reset!

    on_chain do
      post relay_username_account_path, params: { token: token, signed_tx: "x" }, as: :json
      refute_equal 200, response.status
      post username_status_account_path, params: { token: token }, as: :json
      refute_equal 200, response.status
      assert_equal 0, @client.count(:send_transaction)
      assert_equal 0, @client.count(:confirm_transaction)
    end
  end

  test "username_status logs the error it swallows, with no provider URL" do
    logged = []
    on_chain do
      token, = start_rename
      boom = ->(*) { raise "exploded at https://mainnet.helius-rpc.com/?api-key=TEST-SENTINEL-NOT-A-REAL-KEY-0000" }

      Rails.logger.stub :warn, ->(message = nil, &block) { logged << (message || block&.call).to_s } do
        Usernames::Rename.stub :new, Struct.new(:x) { define_method(:status, &boom) }.new do
          post username_status_account_path, params: { token: token }, as: :json
        end
      end
    end

    assert_response :success
    assert_equal "pending", response.parsed_body["state"]
    line = logged.find { |entry| entry.include?("[rename][username_status]") }
    assert line, "the swallowed error left no log line"
    assert_match(/RuntimeError/, line)
    assert_no_match(/TEST-SENTINEL/, line)
  end

  test "a status poll never reports a failed read as an outcome" do
    on_chain do
      token, built = start_rename
      relay(token, wallet_sign(built, @wallet))
      @client.status = Net::ReadTimeout.new

      post username_status_account_path, params: { token: token }, as: :json

      assert_response :success
      assert_equal "pending", response.parsed_body["state"]
    end
  end

  # ── limits ───────────────────────────────────────────────────────────────

  test "the relay is limited per wallet" do
    on_chain do
      token, = start_rename
      Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
        travel_to Time.zone.at(Time.current.to_i / 60 * 60) do
          6.times do
            post relay_username_account_path, params: { token: token, signature: "nope" }, as: :json
            assert_response :unprocessable_entity
          end
          post relay_username_account_path, params: { token: token, signature: "nope" }, as: :json
          assert_response :too_many_requests
        end
      end
    end
  end

  test "the relay and the status poll are throttled per user by Rack::Attack" do
    throttles = Rack::Attack.throttles
    assert_equal 10, throttles.fetch("wallet_relay/user").limit
    assert_equal 60, throttles.fetch("wallet_relay_status/user").limit

    request = lambda do |path|
      Rack::Attack::Request.new(Rack::MockRequest.env_for(path, method: "POST", "REMOTE_ADDR" => "203.0.113.9",
                                                                "rack.session" => { Studio.session_key.to_s => 42 }))
    end
    assert_equal "42", throttles["wallet_relay/user"].block.call(request.call("/account/relay_username"))
    assert_equal "42", throttles["wallet_relay_status/user"].block.call(request.call("/account/username_status"))
    assert_equal "42", throttles["wallet_relay_status/user"].block.call(request.call("/cdp/offramp/send_status"))
    assert_nil throttles["wallet_relay/user"].block.call(request.call("/account"))
  end

  # ── nothing keyed leaves the server ──────────────────────────────────────

  test "an RPC error carrying a keyed URL is not sent to the browser" do
    boom = Object.new
    boom.define_singleton_method(:build_set_username) do |*|
      raise Solana::Client::RpcError, "HTTP 503 from https://mainnet.rpc.example.test/?api-key=SECRETKEY123"
    end

    Solana::Vault.stub :new, boom do
      post update_username_account_path, params: { value: NAME }, as: :json
    end

    assert_response :unprocessable_entity
    refute_includes response.body, "SECRETKEY123"
  end
end

require "test_helper"

# [integration] The chain-staging test endpoints answer only in test and
# development. Their routes are drawn `unless Rails.env.production?`, which
# admits a staging or review-app dyno, and they take no sign-in: one replaces
# the chain client and seats wallets in the signer list for the whole process.
# So each one is refused at the request anywhere else, as #grant_web3_wallet
# and its siblings are.
class TestChainStagingGateTest < ActionDispatch::IntegrationTest
  WALLET = "9gACvVbZnyGMdbV5rvR5bH5cXjWWkBtHLrJyUbTBpRkG".freeze

  teardown { TestController.unstage_operator_chain! }

  def in_env(name, &block)
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new(name), &block)
  end

  %w[staging review qa].each do |env|
    test "every chain-staging endpoint is refused in #{env}, and stages nothing" do
      signers = Solana::Config::MULTISIG_SIGNERS.dup

      in_env(env) do
        post "/test/stage_operator_chain", params: { chain: "confirmed", wallets: WALLET }
        assert_response :forbidden
        post "/test/retune_operator_chain", params: { chain: "failed" }
        assert_response :forbidden
        get "/test/operator_chain_calls"
        assert_response :forbidden
        post "/test/stage_reserves", params: { chain: "funded" }
        assert_response :forbidden
      end

      assert_nil TestController.staged_operator_chain, "the chain client was replaced"
      assert_equal signers, Solana::Config::MULTISIG_SIGNERS, "a wallet was seated in the signer list"
    end
  end

  test "control: in test the staging endpoint stages, so the refusal above is the guard's" do
    post "/test/stage_operator_chain", params: { chain: "confirmed", wallets: WALLET }

    assert_response :success
    assert TestController.staged_operator_chain
    assert_includes Solana::Config::MULTISIG_SIGNERS, WALLET

    get "/test/operator_chain_calls"
    assert_response :success
    assert JSON.parse(response.body)["staged"]
  end
end

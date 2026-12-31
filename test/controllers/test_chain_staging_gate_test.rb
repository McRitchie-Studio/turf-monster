require "test_helper"

# [integration] The chain-staging test endpoints answer only in test and
# development. Their routes are drawn `unless Rails.env.production?`, which
# admits a staging or review-app dyno, and they take no sign-in: one replaces
# the chain client and seats wallets in the signer list for the whole process.
# So each one is refused at the request anywhere else, as #grant_web3_wallet
# and its siblings are.
class TestChainStagingGateTest < ActionDispatch::IntegrationTest
  WALLET = Solana::Keypair.generate.to_base58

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

  # The control reads; it does not stage. Staging prepends modules onto
  # Solana::Config and Solana::Vault for the whole process, which is right for
  # the e2e server and wrong for this one: every later test that stubs those
  # classes would run through them.
  test "control: in test the same routes answer, so the refusal above is the guard's" do
    get "/test/operator_chain_calls"
    assert_response :success
    assert_equal false, JSON.parse(response.body)["staged"]

    post "/test/retune_operator_chain", params: { chain: "failed" }
    assert_response :unprocessable_entity
    assert_equal "no staged chain", JSON.parse(response.body)["error"]
  end

  # The guard was a line at the top of each of these four actions. It is now
  # one before_action over every action in the controller
  # (test/controllers/test_controller_env_guard_test.rb asks every route).
  # This holds that the four are still under it, and under no exception.
  test "each chain-staging action runs under the controller's one request guard" do
    guard = TestController._process_action_callbacks.find { |callback| callback.filter == :require_test_or_development }

    assert guard, "the request guard is gone"
    assert_equal :before, guard.kind
    assert_empty guard.instance_variable_get(:@if) + guard.instance_variable_get(:@unless),
                 "the guard no longer covers every action"
    %w[stage_reserves stage_operator_chain operator_chain_calls retune_operator_chain].each do |action|
      assert_includes TestController.action_methods, action
    end
  end
end

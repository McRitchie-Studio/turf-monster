require "test_helper"

# [integration] EVERY TestController action answers only in test and
# development.
#
# THE DEFECT. Twelve actions carried the request guard in their own bodies.
# The rest (reseed, seed_contests, set_username, grant_managed_wallet and the
# others) relied on their route being drawn `unless Rails.env.production?`,
# which admits a staging or review-app dyno. None takes a sign-in.
#
# The routes are read from the router, so an action added tomorrow is asked
# too. The guard is one before_action with no `only:`; the last test holds it
# to that.
class TestControllerEnvGuardTest < ActionDispatch::IntegrationTest
  ROUTES = Rails.application.routes.routes.select { |route| route.defaults[:controller] == "test" }.flat_map do |route|
    path = route.path.spec.to_s.sub("(.:format)", "").sub(":slug", "alex")
    route.verb.split("|").map { |verb| [verb.downcase.to_sym, path, route.defaults[:action]] }
  end.freeze

  def in_env(name, &block)
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new(name), &block)
  end

  test "CONTROL: the router draws the test routes here, the ones that had no guard included" do
    actions = ROUTES.map(&:last)

    assert_operator ROUTES.size, :>=, 30
    %w[reseed seed_contests clear_seeded_contests set_username set_age_verified grant_managed_wallet
       set_quest_state set_game_kickoff create_active_entry set_oauth_mock use_phantom_mock_admin
       hold_open_contests seed_drop_signups set_frozen set_landed_entry set_signing_csp user_info
       stage_operator_chain quest_walk agent_chat_lab].each do |action|
      assert_includes actions, action
    end
  end

  test "every public action has a route, so every action is asked below" do
    routed = ROUTES.map(&:last).uniq.sort
    assert_equal TestController.public_instance_methods(false).map(&:to_s).sort, routed
  end

  %w[staging review qa production].each do |env|
    test "every test route is refused in #{env}, before the action runs" do
      users = User.count
      contests = Contest.count

      in_env(env) do
        ROUTES.each do |verb, path, action|
          send(verb, path)
          assert_response :forbidden, "#{verb.upcase} #{path} (#{action}) answered in #{env}"
          assert_empty response.body, "#{action} rendered something in #{env}"
        end
      end

      assert_equal users, User.count
      assert_equal contests, Contest.count
      assert_nil TestController.staged_operator_chain
    end
  end

  test "CONTROL: in test a route answers, so the refusal above is the guard's" do
    get "/test/operator_chain_calls"
    assert_response :success
    assert_equal false, JSON.parse(response.body)["staged"]
  end

  test "the guard is one before_action over every action, and it runs first" do
    callbacks = TestController._process_action_callbacks.select { |callback| callback.kind == :before }
    guard = callbacks.find { |callback| callback.filter == :require_test_or_development }

    assert guard, "the guard is not a before_action"
    assert_equal :require_test_or_development, callbacks.first.filter, "something runs before the guard"
    assert_empty guard.instance_variable_get(:@if), "the guard is limited with only: or if:"
    assert_empty guard.instance_variable_get(:@unless), "the guard is limited with except: or unless:"

    source = Rails.root.join("app/controllers/test_controller.rb").read
    assert_no_match(/skip_before_action\s+:require_test_or_development/, source)
    assert_no_match(/^\s+return head.*unless Rails\.env/, source, "an action carries its own copy of the guard")
  end
end

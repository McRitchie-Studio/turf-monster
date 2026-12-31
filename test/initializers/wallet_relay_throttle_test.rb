require "test_helper"

# [integration] The Rack::Attack tiers in front of the wallet relay endpoints
# (config/initializers/rack_attack.rb). Each of those requests can spend a
# paid provider call, and a relay can spend the house's fee, so a new POST
# route that defaulted to exempt would ship uncapped. These pin that each
# endpoint is covered, what it is keyed on, and that nothing else is caught.
class WalletRelayThrottleTest < ActiveSupport::TestCase
  def request_for(path, method: "POST", ip: "203.0.113.9", user_id: nil)
    env = Rack::MockRequest.env_for(path, method: method, "REMOTE_ADDR" => ip)
    env["rack.session"] = { Studio.session_key.to_s => user_id } if user_id
    Rack::Attack::Request.new(env)
  end

  def throttle(name)
    Rack::Attack.throttles.fetch(name)
  end

  def key(name, request)
    throttle(name).block.call(request)
  end

  test "the relay is limited to 10 a minute per signed-in user" do
    rule = throttle("wallet_relay/user")

    assert_equal 10, rule.limit
    assert_equal 60, rule.period
    assert_equal "42", key("wallet_relay/user", request_for("/account/relay_username", user_id: 42))
    assert_equal key("wallet_relay/user", request_for("/account/relay_username", user_id: 42, ip: "198.51.100.1")),
                 key("wallet_relay/user", request_for("/account/relay_username", user_id: 42, ip: "198.51.100.2")),
                 "a user is one bucket wherever they call from"
  end

  test "a request with no session is limited by address, not exempt" do
    assert_equal "203.0.113.9", key("wallet_relay/user", request_for("/account/relay_username"))
    assert_equal "203.0.113.9", key("wallet_relay_status/user", request_for("/account/username_status"))
  end

  test "both status endpoints share the 60 a minute tier" do
    rule = throttle("wallet_relay_status/user")

    assert_equal 60, rule.limit
    assert_equal 60, rule.period
    assert_equal "7", key("wallet_relay_status/user", request_for("/account/username_status", user_id: 7))
    assert_equal "7", key("wallet_relay_status/user", request_for("/cdp/offramp/send_status", user_id: 7))
  end

  test "the tiers catch only their own POSTs" do
    assert_nil key("wallet_relay/user", request_for("/account/relay_username", method: "GET", user_id: 1))
    assert_nil key("wallet_relay/user", request_for("/account/username_status", user_id: 1))
    assert_nil key("wallet_relay_status/user", request_for("/account/relay_username", user_id: 1))
    assert_nil key("wallet_relay_status/user", request_for("/account", user_id: 1))
  end

  test "the paths the tiers name are the routes" do
    helpers = Rails.application.routes.url_helpers

    assert_equal "/account/relay_username", helpers.relay_username_account_path
    assert_equal "/account/username_status", helpers.username_status_account_path
    assert_equal "/cdp/offramp/send_status", helpers.cdp_offramp_send_status_path
  end

  # ── the operator's vault relay (turf-admin-pause-server-broadcast) ───────

  test "the operator relay is limited to 10 a minute per admin, on both pages" do
    rule = throttle("operator_relay/user")

    assert_equal 10, rule.limit
    assert_equal 60, rule.period
    assert_equal "5", key("operator_relay/user", request_for("/admin/vault_state/relay", user_id: 5))
    assert_equal "5", key("operator_relay/user", request_for("/admin/vault_init/relay", user_id: 5))
    assert_equal "203.0.113.9", key("operator_relay/user", request_for("/admin/vault_state/relay")),
                 "a request with no session is limited by address, not exempt"
  end

  test "the operator status read is limited to 60 a minute per admin" do
    rule = throttle("operator_relay_status/user")

    assert_equal 60, rule.limit
    assert_equal 60, rule.period
    assert_equal "5", key("operator_relay_status/user", request_for("/admin/vault_state/relay_status", user_id: 5))
    assert_equal "5", key("operator_relay_status/user", request_for("/admin/vault_init/relay_status", user_id: 5))
  end

  test "the operator tiers catch only their own POSTs, and the build is not slowed by them" do
    assert_nil key("operator_relay/user", request_for("/admin/vault_state/relay", method: "GET", user_id: 1))
    assert_nil key("operator_relay/user", request_for("/admin/vault_state/relay_status", user_id: 1))
    assert_nil key("operator_relay/user", request_for("/admin/vault_state/pause", user_id: 1))
    assert_nil key("operator_relay_status/user", request_for("/admin/vault_state/relay", user_id: 1))
    assert_nil key("wallet_relay/user", request_for("/admin/vault_state/relay", user_id: 1))
  end

  test "the paths the operator tiers name are the routes" do
    helpers = Rails.application.routes.url_helpers

    assert_equal "/admin/vault_state/relay", helpers.admin_relay_vault_state_path
    assert_equal "/admin/vault_state/relay_status", helpers.admin_relay_status_vault_state_path
    assert_equal "/admin/vault_init/relay", helpers.admin_relay_vault_init_path
    assert_equal "/admin/vault_init/relay_status", helpers.admin_relay_status_vault_init_path
  end
end

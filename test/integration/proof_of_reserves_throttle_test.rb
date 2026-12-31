require "test_helper"

# [integration] rack-attack is disabled in test, so this calls the throttle's
# discriminator directly (the pattern drop_signup_throttle_test.rb uses): the
# public page fronts the paid RPC provider, so a GET of it produces a key.
class ProofOfReservesThrottleTest < ActiveSupport::TestCase
  def key_for(path, method: "GET")
    env = Rack::MockRequest.env_for(path, method: method)
    env["REMOTE_ADDR"] = "203.0.113.7"
    Rack::Attack.throttles.fetch("proof_of_reserves/ip").block.call(Rack::Attack::Request.new(env))
  end

  test "the page is throttled per IP, with or without a format suffix" do
    assert_equal "203.0.113.7", key_for("/proof-of-reserves")
    assert_equal "203.0.113.7", key_for("/proof-of-reserves.json")
    assert_equal "203.0.113.7", key_for("/proof-of-reserves/")
    assert_equal "203.0.113.7", key_for("/proof-of-reserves", method: "HEAD")
    assert_nil key_for("/proof-of-reserves", method: "POST")
    assert_nil key_for("/proof-of-reserves-archive")
    assert_nil key_for("/contests")
  end

  test "thirty loads a minute" do
    throttle = Rack::Attack.throttles.fetch("proof_of_reserves/ip")
    assert_equal 30, throttle.limit
    assert_equal 60, throttle.period
  end
end

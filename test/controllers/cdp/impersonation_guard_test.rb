require "test_helper"

# OPSEC-046 on the Coinbase ramp: an admin acting as another user reaches no CDP
# endpoint. The guard lives in Cdp::BaseController, so it covers every ramp
# controller; these cases walk each route and pin the guard's place in the chain.
class Cdp::ImpersonationGuardTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  REFUSAL = "Coinbase transfers are disabled while acting as another user.".freeze

  setup do
    @admin = users(:alex)
    @player = users(:jordan)
    # Fixtures bypass Sluggable's set_slug; the impersonation route keys on it.
    [ @admin, @player ].each { |u| u.update_column(:slug, u.send(:name_slug)) }
    grant_managed_wallet!(@player)
    @ramp = CdpRampTransaction.create!(
      user: @player, direction: "offramp", wallet_address: @player.web2_solana_address, wallet_mode: "web2",
      status: "cdp_created", to_address: Solana::Keypair.generate.address,
      sell_amount_value: BigDecimal("19"), sell_amount_currency: "USDC", cashout_deadline_at: 25.minutes.from_now
    )
  end

  def with_cdp_ramp(value = "true")
    original = ENV["ENABLE_CDP_RAMP"]
    value.nil? ? ENV.delete("ENABLE_CDP_RAMP") : ENV["ENABLE_CDP_RAMP"] = value
    yield
  ensure
    original.nil? ? ENV.delete("ENABLE_CDP_RAMP") : ENV["ENABLE_CDP_RAMP"] = original
  end

  def impersonate!
    log_in_as(@admin)
    post admin_impersonate_path(@player.slug)
    assert_equal @player.id, session[:impersonated_user_id], "the admin is acting as the player"
  end

  # Every CDP write, as [path, params].
  def cdp_writes
    ref = { partner_user_ref: @ramp.partner_user_ref }
    [
      [ cdp_onramp_sessions_path, {} ],
      [ cdp_offramp_sessions_path, {} ],
      [ cdp_offramp_confirm_send_path, ref ],
      [ cdp_offramp_prepare_send_path, ref ],
      [ cdp_offramp_cosign_send_path, ref.merge(signed_tx: "AA==") ],
      [ cdp_offramp_sent_path, ref.merge(tx_signature: "sig") ],
      # Reads the chain, and on a landed send records it and queues the poll.
      [ cdp_offramp_send_status_path, ref ]
    ]
  end

  def assert_refused(label)
    assert_response :forbidden, label
    assert_equal REFUSAL, response.parsed_body["error"], label
  end

  test "[unit] the guard is declared once, on the base every CDP controller inherits" do
    controllers = [ Cdp::RampSessionsController, Cdp::OfframpSendsController, Cdp::ReturnsController ]

    controllers.each do |klass|
      assert_operator klass, :<, Cdp::BaseController
      filters = klass._process_action_callbacks.select { |c| c.kind == :before }.map(&:filter)
      assert_includes filters, :refuse_cdp_while_impersonating, klass.name
      assert_operator filters.index(:require_cdp_authentication), :<, filters.index(:refuse_cdp_while_impersonating),
                      "#{klass.name}: a visitor still answers 401 first"
      (filters - Cdp::BaseController._process_action_callbacks.map(&:filter)).each do |own|
        assert_operator filters.index(:refuse_cdp_while_impersonating), :<, filters.index(own),
                        "#{klass.name}: the guard runs before #{own}"
      end
    end
  end

  test "[unit] every route under /cdp is one this test walks" do
    drawn = Rails.application.routes.routes.select { |r| r.defaults[:controller].to_s.start_with?("cdp/") }
                 .reject { |r| r.defaults[:action] == "preflight" }
                 .map { |r| "#{r.defaults[:controller]}##{r.defaults[:action]}" }.uniq.sort

    assert_equal %w[
      cdp/offramp_sends#confirm cdp/offramp_sends#cosign cdp/offramp_sends#prepare
      cdp/offramp_sends#send_status cdp/offramp_sends#sent
      cdp/ramp_sessions#create_offramp cdp/ramp_sessions#create_onramp
      cdp/returns#offramp cdp/returns#onramp cdp/returns#status
    ], drawn, "a new CDP route needs a case here"
  end

  test "[integration] an impersonating admin answers 403 on every CDP write, and nothing is written or queued" do
    with_cdp_ramp do
      impersonate!

      assert_no_enqueued_jobs do
        assert_no_difference -> { CdpRampTransaction.count } do
          cdp_writes.each do |path, params|
            post path, params: params, as: :json
            assert_refused(path)
          end
        end
      end

      @ramp.reload
      assert_equal "cdp_created", @ramp.status
      assert_nil @ramp.confirmed_at, "no send was confirmed for the player"
    end
  end

  test "[integration] the return pages and the status poll refuse too: they write the ramp row" do
    with_cdp_ramp do
      impersonate!

      assert_no_enqueued_jobs do
        [ cdp_onramp_return_path, cdp_offramp_return_path, cdp_ramp_status_path(@ramp.partner_user_ref) ].each do |path|
          get path
          assert_refused(path)
        end
      end

      assert_equal "cdp_created", @ramp.reload.status
    end
  end

  test "[integration] the refusal ends with the impersonation: the admin's own session is not refused" do
    with_cdp_ramp do
      impersonate!
      delete admin_stop_impersonating_path

      post cdp_offramp_confirm_send_path, params: { partner_user_ref: @ramp.partner_user_ref }, as: :json

      assert_response :not_found, "the admin reaches the controller, which finds no ramp of the admin's own"
    end
  end

  test "[integration] control: the player's own session passes the guard on every CDP write" do
    with_cdp_ramp do
      log_in_as(@player)

      cdp_writes.each do |path, params|
        post path, params: params, as: :json

        assert_not_equal 403, response.status, "#{path}: #{response.body}"
        assert_not_equal REFUSAL, response.parsed_body["error"], path
      end
    end
  end

  test "[integration] control: the player's own session passes the guard on the return pages and the status poll" do
    with_cdp_ramp do
      log_in_as(@player)

      get cdp_ramp_status_path(@ramp.partner_user_ref)
      assert_response :success
      assert_equal @ramp.partner_user_ref, response.parsed_body["partner_user_ref"]

      [ cdp_onramp_return_path, cdp_offramp_return_path ].each do |path|
        get path
        assert_not_equal 403, response.status, path
      end
    end
  end

  test "[integration] the kill switch and the sign-in check still answer first" do
    with_cdp_ramp(nil) do
      impersonate!
      post cdp_offramp_sessions_path, as: :json
      assert_response :not_found, "flag off: no surface at all"
    end

    with_cdp_ramp do
      reset!
      post cdp_offramp_sessions_path, as: :json
      assert_response :unauthorized
    end
  end
end

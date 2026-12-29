module Cdp
  # Shared gate for every CDP ramp endpoint (docs/CDP_RAMP_INTEGRATION.md §2):
  # ENABLE_CDP_RAMP is the kill-switch. The routes stay drawn so flipping the
  # env var (no deploy) turns the feature off — when off, every endpoint 404s
  # as if it doesn't exist. PREPENDED so even unauthenticated requests see the
  # 404 (not a login redirect): a dark feature advertises no surface at all.
  class BaseController < ApplicationController
    # CDP endpoints are API surfaces with their own hard auth/origin boundary.
    # Let raw/scanner POSTs reach that boundary instead of Rails' HTML CSRF
    # redirect path, which can otherwise appear as a redirect-followed 200.
    skip_before_action :verify_authenticity_token
    skip_before_action :require_authentication
    prepend_before_action :enforce_cdp_origin_policy
    prepend_before_action :require_cdp_ramp_enabled
    before_action :require_cdp_authentication, unless: :cdp_preflight?
    # OPSEC-046: an admin acting as another user moves none of that user's money.
    # Every ramp endpoint refuses, the reads included: the return pages and the
    # status poll also write the ramp row. Same rule as the wallet withdraw and
    # the key export (WalletsController, AccountsController).
    before_action :refuse_cdp_while_impersonating, unless: :cdp_preflight?

    def preflight
      head :no_content
    end

    private

    def require_cdp_ramp_enabled
      head :not_found unless AppFlags.cdp_ramp?
    end

    # CDP security review (2026-06): ramp endpoints must never turn an
    # unauthenticated raw client into a browser-style redirect that later lands
    # on a 200 app page. These are API endpoints, so reject directly for every
    # requested format.
    def require_cdp_authentication
      return if logged_in?

      render json: { error: "unauthenticated" }, status: :unauthorized
    end

    # API endpoints, so the refusal is a 403 for every requested format, as the
    # authentication refusal above is a 401.
    def refuse_cdp_while_impersonating
      return unless impersonating?

      render json: { error: "Coinbase transfers are disabled while acting as another user." }, status: :forbidden
    end

    # Strict, explicit CORS for the CDP API surface. Same-origin browser calls
    # carry no Origin and pass through to auth. Cross-origin callers only get a
    # response when their Origin is in this allowlist.
    def enforce_cdp_origin_policy
      origin = request.headers["Origin"].to_s
      return if origin.blank?

      unless cdp_allowed_origins.include?(origin)
        head :forbidden
        return
      end

      headers["Access-Control-Allow-Origin"] = origin
      headers["Access-Control-Allow-Credentials"] = "true"
      headers["Access-Control-Allow-Methods"] = "POST, GET, OPTIONS"
      headers["Access-Control-Allow-Headers"] = "Accept, Content-Type, X-CSRF-Token"
      headers["Vary"] = [headers["Vary"], "Origin"].compact.join(", ")
    end

    def cdp_allowed_origins
      configured = ENV["CDP_ALLOWED_ORIGINS"].to_s.split(",").map(&:strip).reject(&:blank?)
      return configured if configured.any?

      hosts = TurfMonster::HostConfig.public_hosts(
        app_host: ENV.fetch("APP_HOST", "turfmonster.media"),
        aliases: TurfMonster::HostConfig.aliases(ENV.fetch("APP_HOST_ALIASES", ""))
      )
      origins = hosts.map { |host| "https://#{host}" }
      origins << "http://localhost:3100" unless Rails.env.production?
      origins
    end

    def cdp_preflight?
      request.request_method == "OPTIONS"
    end
  end
end

# frozen_string_literal: true

require "minitest/mock"

# ActionsHtmlHook: runs a request with studio-engine's actions_html warning hook armed and
# returns the call sites that still pass actions_html to studio/_page_header. The engine's
# hooks (Studio::PageHeader.warning_enabled? and .deprecate_actions_html) expire on its
# deprecation ledger; Minitest's stub raises NameError on a missing method, so the stub
# runs only while both hooks exist. On an engine without them the strict locals refuse
# actions_html, so the page errors and the caller's assert_response catches it.
# Same pattern as the hub's test/support/actions_html_hook.rb (task engine-deprecation-ledger).
module ActionsHtmlHook
  HOOKS = %i[warning_enabled? deprecate_actions_html].freeze

  def capture_actions_html_sites
    sites = []
    unless HOOKS.all? { |hook| Studio::PageHeader.respond_to?(hook) }
      yield
      return sites
    end

    Studio::PageHeader.stub(:warning_enabled?, true) do
      Studio::PageHeader.stub(:deprecate_actions_html, ->(site: nil, **) { sites << site }) { yield }
    end
    sites
  end
end

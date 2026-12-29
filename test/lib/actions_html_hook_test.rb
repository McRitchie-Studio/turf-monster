require "test_helper"

# [unit] ActionsHtmlHook (test/support/actions_html_hook.rb) stubs studio-engine's
# Studio::PageHeader warning hooks only while the engine has them. Minitest's stub raises
# NameError on a missing method, and the hooks expire on the engine's deprecation ledger.
class ActionsHtmlHookTest < ActiveSupport::TestCase
  include ActionsHtmlHook

  test "[unit] arms the hook and collects the call sites while the engine has it" do
    skip "this engine has no actions_html hooks" unless Studio::PageHeader.respond_to?(:deprecate_actions_html)

    sites = capture_actions_html_sites do
      assert Studio::PageHeader.warning_enabled?
      Studio::PageHeader.deprecate_actions_html(site: "app/views/x.html.erb")
    end
    assert_equal [ "app/views/x.html.erb" ], sites
  end

  test "[unit] runs the block with no stub on an engine without the hooks" do
    without_hooks do
      ran = false
      sites = capture_actions_html_sites { ran = true }
      assert ran, "the block runs"
      assert_equal [], sites
    end
  end

  private

  # The next engine: Studio::PageHeader with its warning hooks deleted, put back after.
  def without_hooks
    meta = Studio::PageHeader.singleton_class
    saved = ActionsHtmlHook::HOOKS.select { |hook| meta.method_defined?(hook) }.to_h { |hook| [ hook, meta.instance_method(hook) ] }
    saved.each_key { |hook| meta.send(:remove_method, hook) }
    yield
  ensure
    saved&.each { |hook, method| meta.send(:define_method, hook, method) }
  end
end

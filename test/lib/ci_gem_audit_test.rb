# frozen_string_literal: true

require "test_helper"

# [unit] The gem advisory scan is only worth its CI step while it can run and hides
# nothing. The step itself is pinned in ci_workflow_triggers_test.rb (STATIC_CHECKS).
class CiGemAuditTest < ActiveSupport::TestCase
  test "bin/bundler-audit is executable, since CI calls it directly" do
    assert File.executable?(Rails.root.join("bin/bundler-audit"))
  end

  test "no advisory is ignored" do
    config = YAML.safe_load_file(Rails.root.join("config/bundler-audit.yml"))

    assert_equal [], config.fetch("ignore"),
                 "Update the gem instead. Ignore an advisory only while no fixed version exists: " \
                 "say why on its line in config/bundler-audit.yml, and name it here."
  end
end

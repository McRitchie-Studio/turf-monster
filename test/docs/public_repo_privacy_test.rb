require "test_helper"

# turf-monster is a PUBLIC repo. Its dated security audits, the coverage audit that
# mapped untested money paths, and the card-processor underwriting answers sat in
# docs/ until 2026-12-21; they now live in the private agent tree
# (/Users/alex/projects/.agents/epics/audits/2026-06-legacy/turf-monster/). This
# guard keeps them out. The hub's twin landed with task privacy-purge-history.
class PublicRepoPrivacyTest < ActiveSupport::TestCase
  FORBIDDEN_PATHS = %w[
    docs/SECURITY_AUDIT_2026_05_23.md
    docs/SECURITY_AUDIT_2026_05_31.md
    docs/TEST_COVERAGE_AUDIT_2026_05_24.md
    docs/underwriting
  ].freeze

  # Any new security audit or underwriting record, whatever its date.
  FORBIDDEN_NAME = %r{(\A|/)(SECURITY[_-]AUDIT[^/]*|underwriting)(/|\z)}i

  test "[unit] private records never sit in the public turf-monster tree" do
    present = FORBIDDEN_PATHS.select { |rel| Rails.root.join(rel).exist? }
    assert_empty present, "move these to /Users/alex/projects/.agents/epics/ (private): #{present.join(', ')}"
  end

  test "[unit] no tracked file is a security audit or underwriting record" do
    tracked = `git -C #{Rails.root} ls-files`.split("\n")
    assert_operator tracked.size, :>, 100, "git ls-files read nothing, so this guard examined nothing"
    hits = tracked.grep(FORBIDDEN_NAME)
    assert_empty hits, "keep audits and underwriting out of this public repo: #{hits.join(', ')}"
  end
end

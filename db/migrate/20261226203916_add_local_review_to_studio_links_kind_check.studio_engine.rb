# This migration comes from studio_engine (originally 20261223120000)
# Widens CHECK studio_links_kind_known (20261108160001_add_engine_state_checks)
# by one value, `local_review`: the development-only forever sign-in link a
# task's Local URL card holds (task task-magic-link-forever). Without it a
# desk's database refuses the forever mint with a CheckViolation, and the mint
# falls back to the 24-hour link.
#
# Production takes the wider list too. That admits no forever link there: the
# model refuses to mint or redeem a local_review row in production
# (Studio::Link.local_review_allowed?), so the CHECK stays the guard against a
# typo'd kind, and the model is the guard against this one.
#
# The list is this migration's own frozen copy, as in the migration it widens.
# A host without the table is skipped. A host without the earlier constraint
# gets the wide one (the earlier migration then finds a constraint and skips).
# A second run changes nothing.
#
# `down` restores the narrow list, and refuses while a local_review row exists,
# naming the count: delete those rows (they are desk links), then roll back.
class AddLocalReviewToStudioLinksKindCheck < ActiveRecord::Migration[7.2]
  LOCK_TIMEOUT = "10s"
  NAME = "studio_links_kind_known"
  KINDS = %w[magic_link referral local_review].freeze
  PREVIOUS_KINDS = %w[magic_link referral].freeze

  def up
    replace_check(KINDS)
  end

  def down
    replace_check(PREVIOUS_KINDS)
  end

  private

  def replace_check(values)
    return unless table_exists?(:studio_links)
    return if current_values == values

    set_lock_timeout
    refuse_strays!(values)
    remove_check_constraint :studio_links, name: NAME, if_exists: true
    add_check_constraint :studio_links, expression(values), name: NAME
  end

  def current_values
    check = check_constraints(:studio_links).find { |c| c.name == NAME }
    check&.expression.to_s.scan(/'((?:[^']|'')*)'/).flatten
  end

  def set_lock_timeout
    return unless postgres?

    execute "SET LOCAL lock_timeout = '#{LOCK_TIMEOUT}'"
  end

  def list(values) = values.map { |value| connection.quote(value) }.join(", ")

  # The spelling AddEngineStateChecks#expression uses, for the same reason: on
  # Postgres it dumps the same before and after a schema.rb load.
  def expression(values)
    col = connection.quote_column_name("kind")
    return "#{col} IN (#{list(values)})" unless postgres?

    array = values.map { |value| "#{connection.quote(value)}::character varying::text" }.join(", ")
    "(#{col})::text = ANY (ARRAY[#{array}])"
  end

  def postgres? = connection.adapter_name.downcase.include?("postgres")

  def refuse_strays!(values)
    strays = connection.select_rows(<<~SQL.squish)
      SELECT kind, COUNT(*) FROM studio_links
      WHERE kind IS NOT NULL AND kind NOT IN (#{list(values)}) GROUP BY kind ORDER BY kind
    SQL
    return if strays.empty?

    found = strays.map { |value, count| "#{value.inspect} (#{count})" }.join(", ")
    raise ActiveRecord::MigrationError,
          "studio_links.kind holds values outside #{values.inspect}: #{found}. " \
          "Resolve those rows, then migrate again."
  end
end

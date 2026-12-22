require "test_helper"
require Rails.root.join("e2e/seed_fixture_clock").to_s

# e2e/seed.rb's fixture weeks, held to a clock past the whole 2026 schedule: the
# Playwright boards must open pickable whatever today's date is.
class E2eFixtureClockTest < ActiveSupport::TestCase
  WEEK_15_KICKOFF = Time.utc(2026, 12, 18, 1, 15) # a Thursday night

  setup do
    E2eFixtureClock::WEEKS.each_with_index do |week, index|
      slate = Slate.create!(name: "NFL 2026 Week #{week}", slug: "nfl-2026-week-#{week}", week: week,
                            starts_at: WEEK_15_KICKOFF + index.weeks)
      game = Game.create!(week: week, home_team_slug: "team-a", away_team_slug: "team-#{%w[b c d][index]}",
                          kickoff_at: WEEK_15_KICKOFF + index.weeks, status: "scheduled")
      SlateMatchup.create!(slate: slate, team_slug: "team-a", opponent_team_slug: game.away_team_slug,
                           game_slug: game.slug, week: week, status: "pending")
    end
  end

  test "a schedule in the past slides forward whole weeks until Week 15 opens a week out" do
    travel_to Time.utc(2027, 3, 1, 12)

    shift = E2eFixtureClock.shift_nfl_weeks_ahead!

    kickoffs = fixture_games.map(&:kickoff_at)
    assert_operator kickoffs.min, :>=, 1.week.from_now
    assert_operator kickoffs.min, :<, 2.weeks.from_now, "the shift is the fewest whole weeks"
    assert_equal 0, (shift % 1.week).to_i, "whole weeks keep each game's weekday"
    assert_equal [0, 1, 2], kickoffs.map { |at| ((at - kickoffs.min) / 1.week).round }, "week order holds"
    assert_equal kickoffs.min, Slate.find_by!(name: "NFL 2026 Week 15").starts_at
  end

  test "a schedule still a week ahead is left alone" do
    travel_to WEEK_15_KICKOFF - 2.weeks

    assert_equal 0, E2eFixtureClock.shift_nfl_weeks_ahead!.to_i
    assert_equal WEEK_15_KICKOFF, fixture_games.map(&:kickoff_at).min
  end

  test "a fixture contest whose first game has kicked off fails the seed by name" do
    travel_to WEEK_15_KICKOFF + 1.day
    contest = Contest.new(name: "NFL 2026 Week 15", entry_fee_cents: 1900, status: "open", max_entries: 30,
                          contest_type: "standard", starts_at: 1.week.from_now, rank: 100,
                          slate: Slate.find_by!(name: "NFL 2026 Week 15"))
    contest.skip_onchain_callback = true
    contest.save!
    contest.update_column(:slug, "world-cup-2026")

    error = assert_raises(RuntimeError) { E2eFixtureClock.assert_contests_ahead! }
    assert_match(/world-cup-2026 first kicks off/, error.message)

    E2eFixtureClock.shift_nfl_weeks_ahead!
    assert_nothing_raised { E2eFixtureClock.assert_contests_ahead! }
  end

  private

  def fixture_games
    Game.where(week: E2eFixtureClock::WEEKS, home_team_slug: "team-a").order(:week).to_a
  end
end

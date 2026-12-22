# Keeps the e2e NFL fixture weeks ahead of the clock. Loaded by e2e/seed.rb;
# test/seeds/e2e_fixture_clock_test.rb holds it to a date past the schedule.
#
# The fixture contests (world-cup-2026 on Week 17, nfl-weeks-15-17) sit on the
# real 2026 schedule, whose kickoffs pass: Week 15 locked every card on
# 2026-12-17 and reddened four specs on every turf PR. db/seeds.rb writes the
# real dates back on every run, so the shift re-applies each time.
module E2eFixtureClock
  WEEKS = [15, 16, 17].freeze
  LEAD = 1.week
  CONTEST_SLUGS = %w[world-cup-2026 nfl-weeks-15-17].freeze

  module_function

  # Slides the fixture weeks' games forward in WHOLE weeks, so weekday and week
  # order hold, until the first opens at least LEAD from now. Answers the shift.
  def shift_nfl_weeks_ahead!(year: 2026, now: Time.current)
    slates = Slate.where(name: WEEKS.map { |week| "NFL #{year} Week #{week}" })
    games = Game.where(slug: SlateMatchup.where(slate: slates).select(:game_slug)).where.not(kickoff_at: nil)
    earliest = games.minimum(:kickoff_at)
    return 0.weeks if earliest.nil? || earliest >= now + LEAD

    shift = ((now + LEAD - earliest) / 1.week).ceil.weeks
    games.find_each { |game| game.update_columns(kickoff_at: game.kickoff_at + shift) }
    slates.where.not(starts_at: nil).find_each { |slate| slate.update_columns(starts_at: slate.starts_at + shift) }
    shift
  end

  # Fails the seed by name, rather than as a dozen locked-board specs downstream.
  def assert_contests_ahead!(slugs = CONTEST_SLUGS, now: Time.current)
    Contest.where(slug: slugs).find_each do |contest|
      first = contest.first_kickoff_at
      next if first && first > now

      raise "e2e seed: #{contest.slug} first kicks off at #{first.inspect}, not in the future"
    end
  end
end

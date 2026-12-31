require "test_helper"

# [unit] Solana::WallClock: the hard bound the operator relay puts around its
# RPC calls. Every bound here is measured on the monotonic clock.
class Solana::WallClockTest < ActiveSupport::TestCase
  def elapsed
    started = Solana::WallClock.clock
    yield
    Solana::WallClock.clock - started
  end

  test "a block that finishes in time returns its value" do
    assert_equal :done, Solana::WallClock.within(1) { :done }
  end

  test "a block that does not finish is cut off at the bound, and the caller is told Spent" do
    took = elapsed do
      assert_raises(Solana::WallClock::Spent) { Solana::WallClock.within(0.2) { sleep 5 } }
    end

    assert_operator took, :>=, 0.2
    assert_operator took, :<, 1.5, "the block ran #{took.round(2)}s under a 0.2s bound"
  end

  test "a deadline already passed runs nothing" do
    ran = false

    assert_raises(Solana::WallClock::Spent) { Solana::WallClock.before(Solana::WallClock.clock - 1) { ran = true } }
    assert_raises(Solana::WallClock::Spent) { Solana::WallClock.within(0) { ran = true } }
    assert_not ran
  end

  # The classes between the relay and the socket rescue StandardError to turn
  # an RPC fault into an answer. A cut they could swallow would be no bound.
  test "a rescue of StandardError inside the block does not swallow the cut" do
    swallowed = false
    took = elapsed do
      assert_raises(Solana::WallClock::Spent) do
        Solana::WallClock.within(0.2) do
          begin
            sleep 5
          rescue StandardError
            swallowed = true
            sleep 5
          end
        end
      end
    end

    assert_not swallowed
    assert_operator took, :<, 1.5
  end

  test "two blocks on one deadline share its time: the second gets what the first left" do
    deadline = Solana::WallClock.clock + 0.4
    took = elapsed do
      Solana::WallClock.before(deadline) { sleep 0.25 }
      assert_raises(Solana::WallClock::Spent) { Solana::WallClock.before(deadline) { sleep 5 } }
    end

    assert_operator took, :<, 1.5
  end

  test "an error of the block's own is raised as it is" do
    assert_raises(ArgumentError) { Solana::WallClock.within(1) { raise ArgumentError, "its own" } }
  end

  # Solana::ClientLogger writes its audit row under `uninterrupted`: a cut
  # must not land in the middle of a database write.
  test "uninterrupted holds the cut back until its block ends" do
    finished = false

    assert_raises(Solana::WallClock::Spent) do
      Solana::WallClock.within(0.1) do
        Solana::WallClock.uninterrupted do
          sleep 0.4
          finished = true
        end
        sleep 5
      end
    end
    assert finished, "the cut landed inside the uninterrupted block"
  end
end

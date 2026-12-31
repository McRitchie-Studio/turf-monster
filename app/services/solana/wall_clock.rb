require "timeout"

module Solana
  # A hard wall-clock bound around a block of Solana RPC calls.
  #
  # WHY IT EXISTS. Solana::Client's wait budget and Solana::Deadline bound the
  # SLEEPS between a call's attempts. Neither bounds the time one attempt
  # spends on the wire: the gem opens for up to 10 seconds and reads for up to
  # 30, and it retries a read timeout. So one call to an RPC provider that
  # accepts the connection and never answers runs for about 95 seconds under a
  # five-second wait budget (three 30-second reads and the waits between
  # them). The emergency pause made three such calls in a row.
  #
  # `within` and `before` end the block when the time is up, wherever it is:
  # in a connect, a read, or a wait between retries.
  #
  # WHAT A CALLER MAY CONCLUDE FROM Spent. Only that the block did not finish.
  # A read that was cut off told nothing. A SEND that was cut off may have
  # left: the request body is written before the answer is read, so the
  # caller must treat that wire as possibly on its way.
  #
  # USE IT ONLY AROUND RPC CALLS. The cut is an asynchronous exception
  # (Timeout.timeout), which is safe for a socket this thread owns and unsafe
  # around a database write. The one database write under these blocks is the
  # RPC audit row (Solana::ClientLogger), which runs under `uninterrupted`.
  module WallClock
    # The time ran out. Raised OUTSIDE the block, as an ordinary error.
    class Spent < StandardError
      def initialize(message = "the RPC provider did not answer in time")
        super
      end
    end

    # What ends the block. An Exception, not a StandardError, so that no
    # `rescue => e` between here and the socket can swallow it: the classes in
    # between rescue StandardError to turn an RPC fault into an answer
    # (Solana::SignedRelay#read_status, #broadcast), and a cut is not a fault
    # of the RPC call.
    class Cut < Exception; end # rubocop:disable Lint/InheritException

    def self.clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Runs the block for at most `seconds`. Raises Spent when they pass first,
    # and without running the block when there are none.
    def self.within(seconds, &block)
      before(clock + seconds, &block)
    end

    # Runs the block until `deadline`, a `clock` value. Blocks that share one
    # budget take the same deadline.
    def self.before(deadline)
      left = deadline - clock
      raise Spent unless left.positive?

      begin
        Timeout.timeout(left, Cut) { yield }
      rescue Cut
        raise Spent
      end
    end

    # Runs the block with the cut held back until it ends. For the few lines
    # under a bound that must finish once they start.
    def self.uninterrupted(&block)
      Thread.handle_interrupt(Cut => :never, &block)
    end
  end
end

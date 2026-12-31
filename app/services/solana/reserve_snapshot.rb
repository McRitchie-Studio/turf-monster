module Solana
  # One read of the reserves (Solana::ReserveReader), and what the page may
  # honestly say about it. Amounts are integer base units throughout.
  #
  #   status :ok           every listed contest was read
  #          :partial      some were, some were not
  #          :unavailable  none were
  #
  # The totals and the solvency verdict exist only on a complete read: a sum
  # that leaves a contest out is a wrong number, not a smaller one.
  class ReserveSnapshot
    attr_reader :status, :rows, :read_at, :last_good_at

    def self.from_h(hash)
      new(**hash.slice(:status, :rows, :read_at, :last_good_at))
    end

    def initialize(status:, rows:, read_at:, last_good_at:)
      @status = status
      @rows = rows
      @read_at = read_at
      @last_good_at = last_good_at
    end

    def to_h
      { status: status, rows: rows, read_at: read_at, last_good_at: last_good_at }
    end

    def complete?
      status == :ok
    end

    # The row for a contest; a contest the snapshot never covered is unreadable.
    def row(contest_pda)
      rows[contest_pda] || { state: :unreadable, reason: "This contest was not part of the read." }
    end

    # Every listed Contest account read as absent. The reader calls that
    # :unavailable (see ReserveReader); the page says which kind it is.
    def none_found?
      rows.any? && rows.values.all? { |row| row[:state] == :missing }
    end

    def unreadable_count
      rows.values.count { |row| row[:state] == :unreadable }
    end

    # nil unless the read is complete.
    def reserves_base_units
      owing_rows.sum { |row| row[:pool_base_units] } if complete?
    end

    def obligations_base_units
      owing_rows.sum { |row| row[:contest][:prize_base_units] } if complete?
    end

    # :solvent, :short, or :unknown when the read is not complete.
    def solvency
      return :unknown unless complete?

      reserves_base_units >= obligations_base_units ? :solvent : :short
    end

    # Whether a contest's pool covers its guaranteed prize; nil when unread.
    def covered?(contest_pda)
      row = row(contest_pda)
      return nil unless row[:state] == :ok

      row[:pool_base_units] >= row[:contest][:prize_base_units]
    end

    private

    def owing_rows
      rows.values.select { |row| row[:state] == :ok && ReserveReader::OWING_STATUSES.include?(row[:contest][:status]) }
    end
  end
end

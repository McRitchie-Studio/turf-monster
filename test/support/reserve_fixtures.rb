# Chain answers for Solana::ReserveReader: account bytes in the layouts the
# program and the SPL token program write, and a client that answers
# getMultipleAccounts from a table and counts every call made to it.
module ReserveFixtures
  STATUS = { "Open" => 0, "Locked" => 1, "Settled" => 2, "Cancelled" => 3 }.freeze

  module_function

  # A Contest account: season 7, a 19 USDC fee, 12 of 30 entries.
  def contest_bytes(slug: "alpha", prize: 150_000_000, payouts: [100_000_000, 50_000_000], status: "Open")
    [
      Solana::ReserveReader::CONTEST_DISCRIMINATOR,
      Digest::SHA256.digest(slug), # contest_id: the account names its own contest
      "\x00".b * 64,
      [7].pack("V"),
      [prize].pack("Q<"),
      ([19_000_000] + [0] * 15).pack("Q<*"),
      ([0] * 16).pack("Q<*"),
      [30, 12].pack("V2"),
      [STATUS.fetch(status)].pack("C"),
      [payouts.length].pack("V"),
      payouts.pack("Q<*"),
      "\xFF".b,
      [0, 0].pack("Q<2"),
      "\x00".b * 16
    ].join.b
  end

  def contest_account(owner: Solana::Config::PROGRAM_ID, **fields)
    account(contest_bytes(**fields), owner: owner)
  end

  # An SPL token account holding `amount` base units of `mint`.
  def pool_account(amount, mint: Solana::Config::USDC_MINT, owner: Solana::ReserveReader::TOKEN_PROGRAM)
    bytes = Solana::Keypair.decode_base58(mint).b + ("\x00".b * 32) + [amount].pack("Q<")
    account(bytes + ("\x00".b * (Solana::ReserveReader::TOKEN_ACCOUNT_LEN - bytes.bytesize)), owner: owner)
  end

  def account(bytes, owner:)
    { "data" => [Base64.strict_encode64(bytes), "base64"], "owner" => owner, "lamports" => 1, "executable" => false }
  end

  def target(slug)
    Solana::ReserveReader::Target.new(
      slug: slug,
      contest_pda: Solana::Keypair.encode_base58(Digest::SHA256.digest("contest:#{slug}")),
      prize_pool_pda: Solana::Keypair.encode_base58(Digest::SHA256.digest("pool:#{slug}"))
    )
  end

  # Answers getMultipleAccounts from `accounts` (address => account or nil).
  # `answer:` replaces the whole result; `raises:` fails the call.
  class Client
    attr_reader :calls

    def initialize(accounts = {}, answer: nil, raises: nil)
      @accounts = accounts
      @answer = answer
      @raises = raises
      @calls = []
    end

    private

    def call(method, params = [])
      @calls << [method, params]
      raise @raises if @raises
      return @answer.call(params) if @answer

      { "context" => { "slot" => 1 }, "value" => params.first.map { |address| @accounts[address] } }
    end
  end
end

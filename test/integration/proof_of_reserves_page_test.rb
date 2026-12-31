require "test_helper"
require "support/reserve_fixtures"

# [integration] /proof-of-reserves renders what the SERVER read from chain. The
# response already holds every figure; the page carries no controller and no
# RPC endpoint of its own. A failed read is "Balance unavailable" with the time
# of the last good read, never a blank and never a zero.
class ProofOfReservesPageTest < ActionDispatch::IntegrationTest
  include ReserveFixtures

  CONTEST_PDA = "4Nd1mBQtrMJVYVfKf2PJy9NZUZdTAsp7D4xWLs4gDB4T".freeze
  SIGNATURE = "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW".freeze

  setup do
    @contest = contests(:one)
    @contest.update_columns(onchain_contest_id: CONTEST_PDA, onchain_tx_signature: SIGNATURE)
    @pool_pda = Solana::Keypair.encode_base58(Solana::Vault.new.prize_pool_pda(@contest.slug).first)
    @cache = ActiveSupport::Cache::MemoryStore.new
  end

  # GETs the page with the chain answered by `client` and a live cache.
  def visit(client)
    previous = Rails.cache
    Rails.cache = @cache
    Solana::Config.stub(:client, client) do
      ErrorLog.stub(:capture!, nil) { get proof_of_reserves_path }
    end
    assert_response :success
    css_select('[data-test="proof-of-reserves"]').first
  ensure
    Rails.cache = previous
  end

  def chain(pool: pool_account(150_000_000), contest: contest_account(slug: @contest.slug))
    ReserveFixtures::Client.new({ CONTEST_PDA => contest, @pool_pda => pool })
  end

  def explorer_links(row)
    row.css('[data-field="links"] a').map { |a| a["href"] }
  end

  test "when no listed Contest account is found the banner says unavailable, not Solvent at $0.00" do
    root = visit(chain(pool: nil, contest: nil))

    assert_equal "unavailable", root["data-reserves-status"]
    banner = root.css('[data-field="solvency"]').text.strip
    assert_equal "Balance unavailable", banner
    assert_no_match(/Solvent/, root.text)
    assert_no_match(/\$0\.00/, root.text, "no total is printed for a read that found nothing")
    assert_match(/None of the 1 listed contest accounts was found on chain/, root.css('[data-field="unavailable"]').text.squish)
  end

  test "a Contest address that holds another contest's account shows no balance for it" do
    root = visit(chain(contest: contest_account(slug: "some-other-contest")))

    assert_equal "unavailable", root["data-reserves-status"]
    assert_equal "Balance unavailable", root.css('[data-field="solvency"]').text.strip
  end

  test "the page renders the balances the server read, with one provider call" do
    client = chain
    root = visit(client)

    assert_equal "ok", root["data-reserves-status"]
    assert_equal 1, client.calls.length
    assert_equal "getMultipleAccounts", client.calls.first.first
    assert_equal [CONTEST_PDA, @pool_pda], client.calls.first.last.first

    assert_equal "Solvent", root.at_css('[data-field="solvency"]').text.strip
    assert_includes root.at_css('[data-field="solvency"]')["class"], "text-mint"
    assert_equal "$150.00", root.at_css('[data-field="reserves"]').text.strip
    assert_equal "$150.00", root.at_css('[data-field="obligations"]').text.strip
    assert_match(/Read from chain .* UTC/, root.at_css('[data-field="readAt"]').text)
    assert_nil root.at_css('[data-field="unavailable"]')

    row = root.at_css(%([data-test="reserves-row"][data-contest-pda="#{CONTEST_PDA}"]))
    assert_equal "ok", row["data-state"]
    assert_equal "Open", row.at_css('[data-field="status"]').text.strip
    assert_equal "7", row.at_css('[data-field="seasonId"]').text
    assert_equal "$150.00", row.at_css('[data-field="prizePool"]').text
    assert_equal "Funds the guaranteed prize", row.at_css('[data-field="poolNote"]').text
    assert_equal "$150.00", row.at_css('[data-field="prizes"]').text
    assert_equal "12", row.at_css('[data-field="currentEntries"]').text
    assert_equal "30", row.at_css('[data-field="maxEntries"]').text
    assert_equal "$19.00", row.at_css('[data-field="entryFee"]').text
    assert_equal "1st $100.00 2nd $50.00", row.at_css('[data-field="payoutList"]').text.squish
  end

  test "the page carries no controller, no script and no RPC endpoint of its own" do
    root = visit(chain)
    attributes = [root, *root.css("*")].flat_map { |node| node.attribute_nodes.map(&:name) }
    assert_empty attributes.grep(/controller|-target\z|-value\z|\Ax-|\A@|\Aon[a-z]+\z/)
    assert_empty root.css("script")
    assert_no_match(/rpc-url|api\.(?:mainnet-beta|devnet|testnet)\.solana\.com/i, root.to_html)
    assert_no_match(/from your browser/i, response.body)
  end

  test "a second load inside the cache window makes no provider call" do
    client = chain
    visit(client)
    visit(client)
    assert_equal 1, client.calls.length
  end

  test "when the read fails the page says balance unavailable, never zero, and keeps the Explorer links" do
    good_at = Time.utc(2026, 12, 30, 17, 0, 0)
    travel_to(good_at) { visit(chain) }
    @cache.delete(Solana::ReserveReader.cache_key([Solana::ReserveReader::Target.new(slug: @contest.slug, contest_pda: CONTEST_PDA, prize_pool_pda: @pool_pda)]))

    root = travel_to(good_at + 10.minutes) { visit(ReserveFixtures::Client.new(raises: Errno::ECONNREFUSED.new)) }

    assert_equal "unavailable", root["data-reserves-status"]
    assert_equal "Balance unavailable", root.at_css('[data-field="solvency"]').text.strip
    assert_equal "Unavailable", root.at_css('[data-field="reserves"]').text.strip
    assert_equal "Unavailable", root.at_css('[data-field="obligations"]').text.strip
    banner = root.at_css('[data-test="reserves-banner"] [data-field="unavailable"]')
    assert_includes banner.text.squish, "The chain could not be read Dec 30, 2026 17:10:00 UTC"
    assert_includes banner.text.squish, "This does not mean the reserves are empty."
    assert_includes banner.text.squish, "Last good read: Dec 30, 2026 17:00:00 UTC."
    assert_equal "2026-12-30T17:00:00Z", banner.at_css('[data-field="lastGood"] time')["datetime"]

    row = root.at_css('[data-test="reserves-row"]')
    assert_equal "unreadable", row["data-state"]
    assert_equal "Unavailable", row.at_css('[data-field="status"]').text.strip
    assert_includes row.at_css('[data-field="unavailable"]').text.squish, "Balance unavailable"
    assert_includes row.at_css('[data-field="unavailable"]').text.squish, "This is not a zero balance."
    assert_includes row.at_css('[data-field="unavailable"]').text.squish, "Last good read: Dec 30, 2026 17:00:00 UTC."
    assert_nil row.at_css('[data-field="prizePool"]')
    assert_no_match(/\$0\.00/, root.text, "a failed read rendered a zero")
    assert_no_match(/Undercollateralized|Solvent/, root.text)

    cluster = Solana::Config::NETWORK == "mainnet-beta" ? "" : "?cluster=#{Solana::Config::NETWORK}"
    assert_equal ["https://explorer.solana.com/address/#{CONTEST_PDA}#{cluster}",
                  "https://explorer.solana.com/address/#{@pool_pda}#{cluster}",
                  "https://explorer.solana.com/tx/#{SIGNATURE}#{cluster}"], explorer_links(row)
  end

  test "a failure with no good read on record says so" do
    root = visit(ReserveFixtures::Client.new(raises: Solana::Client::HttpError.new("Too many requests", code: 429)))
    assert_includes root.at_css('[data-test="reserves-banner"] [data-field="lastGood"]').text.squish, "No good read is on record."
  end

  test "a malformed answer is unavailable too" do
    root = visit(ReserveFixtures::Client.new(answer: ->(_) { { "value" => "nope" } }))
    assert_equal "unavailable", root["data-reserves-status"]
    assert_no_match(/\$0\.00/, root.text)
  end

  test "a pool short of its prize reads undercollateralized, in danger ink" do
    root = visit(chain(pool: pool_account(149_990_000)))
    assert_equal "Undercollateralized", root.at_css('[data-field="solvency"]').text.strip
    assert_includes root.at_css('[data-field="solvency"]')["class"], "text-danger-ink"
    assert_equal "$149.99", root.at_css('[data-field="prizePool"]').text
    note = root.at_css('[data-field="poolNote"]')
    assert_equal "Short of guaranteed prize", note.text
    assert_includes note["class"], "text-danger-ink"
  end

  test "a prize-pool account absent on chain is a real zero and is labelled absent" do
    root = visit(chain(pool: nil))
    assert_equal "ok", root["data-reserves-status"]
    assert_equal "$0.00", root.at_css('[data-field="prizePool"]').text
    assert_equal "No prize-pool account on chain", root.at_css('[data-field="poolNote"]').text
    assert_equal "Undercollateralized", root.at_css('[data-field="solvency"]').text.strip
  end

  test "a settled contest owes nothing and is not called short" do
    root = visit(chain(pool: nil, contest: contest_account(slug: @contest.slug, status: "Settled")))
    assert_equal "Solvent", root.at_css('[data-field="solvency"]').text.strip
    assert_equal "$0.00", root.at_css('[data-field="obligations"]').text.strip
    assert_equal "Settled: no prize is owed from this pool", root.at_css('[data-field="poolNote"]').text
  end

  test "a Contest account absent on chain says so and keeps its links" do
    root = visit(chain(contest: nil, pool: nil))
    row = root.at_css('[data-test="reserves-row"]')
    assert_equal "missing", row["data-state"]
    assert_equal "Contest account not found on chain.", row.at_css('[data-field="missing"]').text
    assert_equal 3, explorer_links(row).length
  end

  test "with no on-chain contest the page says so and reads nothing" do
    @contest.update_columns(onchain_contest_id: nil)
    client = chain
    root = visit(client)
    assert_includes root.text, "No on-chain contests right now."
    assert_empty root.css('[data-test="reserves-row"]')
    assert_empty client.calls
  end
end

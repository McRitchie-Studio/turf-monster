require "test_helper"

# Component coverage for the shared "Top up in Phantom" button on /account
# (ui-only) and the card it opens, modals/_phantom_topup.
#
# THE POINT OF THIS FILE. The card is a SIGNPOST, deliberately, and the last
# test pins why. A web page cannot open Phantom's Buy screen on desktop: Chrome
# blocks chrome-extension:// navigation, and Phantom's desktop build implements
# NONE of the phantom_deep_link_* methods it injects — all 22 answer "isn't
# implemented" (swept on the operator's own wallet, 2026-09-06). A button was
# built, shipped and removed over that. See modals/_phantom_topup for the full
# list of what was tried, so nobody re-runs the search.
#
# The gate is wallet_kind == :phantom rather than solana_connected?, because
# every account gets an after_create managed wallet — so solana_connected? is
# true for people with no extension to click.
class AccountsPhantomTopupButtonTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:jordan)
  end

  # Stub the vault so any balance read NoMethodErrors → rescues to nil/0 (never
  # hits RPC). The stub must not respond to #call or minitest invokes it.
  # Same shape as AccountsBuyUsdcButtonTest.
  def get_account
    Solana::Vault.stub :new, Object.new do
      get account_path
    end
  end

  def managed!(user = @user)
    user.update!(web2_solana_address: "ManagedWallet#{SecureRandom.hex(4)}",
                 encrypted_web2_solana_private_key: "x", web3_solana_address: nil)
  end

  def phantom!(user = @user)
    user.update!(web3_solana_address: "PhantomWallet#{SecureRandom.hex(4)}",
                 web2_solana_address: nil, encrypted_web2_solana_private_key: nil)
  end

  test "Phantom user sees the button wired to the phantom-topup modal" do
    phantom!
    log_in_as @user
    get_account
    assert_response :success

    assert_select "button[data-phantom-topup-button]", count: 1
    assert_includes response.body, "$store.modals.open('phantom-topup', {})"
    # The trigger has a modal to open — host_extras registers the partial.
    assert_includes response.body, "$store.modals.current().id === 'phantom-topup'"
  end

  test "managed-wallet user never sees the button" do
    managed!
    log_in_as @user
    get_account
    assert_response :success

    # solana_connected? is TRUE here — this asserts the gate is wallet_kind,
    # not connectedness. Gating on the latter would show a managed user an
    # instruction to click an extension icon they do not have.
    assert @user.reload.solana_connected?, "fixture should be a connected managed wallet"
    assert_select "[data-phantom-topup-button]", count: 0
  end

  test "no wallet at all → no button" do
    @user.update_columns(web2_solana_address: nil, encrypted_web2_solana_private_key: nil,
                         web3_solana_address: nil)
    log_in_as @user
    get_account
    assert_response :success

    assert_select "[data-phantom-topup-button]", count: 0
  end

  test "the card carries both steps and the copyable address" do
    phantom!
    log_in_as @user
    get_account
    assert_response :success

    # The instruction itself, not merely the card's presence: these two lines
    # ARE the feature, and a card that renders without them is the failure this
    # test exists to catch.
    assert_match(/Click the .*Phantom icon.*in\s+your Chrome toolbar/m, response.body)
    assert_match(/Choose .*Buy.*, then\s+.*USDC.*, and enter an amount/m, response.body)

    # The address half — the element that shows it and the button that copies it.
    assert_select "[data-phantom-topup-address]", count: 1
    assert_select "button[data-phantom-topup-copy]", count: 1
    assert_includes response.body,
      "navigator.clipboard.writeText($store.session.address)"
  end

  test "the card's x-data survives HTML attribute parsing" do
    phantom!
    log_in_as @user
    get_account
    assert_response :success

    # THE GUARD THIS FILE WAS MISSING. x-data is the value of a double-quoted
    # attribute, so one stray double-quote inside it — in a COMMENT is enough —
    # ends the attribute early. Alpine then throws SyntaxError and every binding
    # in this card dies: Copy, the spinner, both hints. That happened here, and
    # nothing caught it: the server-rendered markup is unchanged, so every
    # assert_select and assert_includes above stayed green over a dead card.
    #
    # Parsing the attribute the way a BROWSER does is what makes the difference.
    # Nokogiri truncates it at the stray quote exactly as Chrome does, so the
    # tail of the expression simply is not there to be found.
    root = css_select("[data-phantom-topup-address]").first
    assert root, "the card should be in the page"
    x_data = css_select("div[x-data]").map { |n| n["x-data"] }
                                      .find { |v| v.to_s.include?("copied") }
    assert x_data, "the card's x-data should survive parsing intact"

    # The TAIL of the object — present only if the attribute was never
    # truncated. It must name the LAST member, not any member: a quote halfway
    # through would still leave the earlier ones intact and this green.
    assert_includes x_data, "copied", "x-data truncated before copied"
    assert_match(/\}\s*\)\s*\z/m, x_data.strip + ")",
                 "x-data should close cleanly")
    refute_includes x_data, '"', "a double-quote inside x-data ends the attribute"
  end

  test "the card links nowhere into chrome-extension:// (it cannot work)" do
    phantom!
    log_in_as @user
    get_account
    assert_response :success

    # Chrome blocks renderer-initiated navigation to an extension resource that
    # is not web-accessible, and popup.html is not one. A link here would fail
    # silently for every user, so its absence is a contract, not a coincidence.
    refute_match(/chrome-extension:\/\//, response.body,
                 "a page cannot navigate to the Phantom popup — see modals/_phantom_topup")
  end
end

require "test_helper"

# Component coverage for the shared "Top up in Phantom" button on /account
# (ui-only) and the card it opens, modals/_phantom_topup.
#
# THE POINT OF THIS FILE. The button opens Phantom's Buy USDC screen for real,
# via window.phantom.app.buy() → phantom_deep_link_onramp. It took four rounds
# to find that API because window.phantom's namespaces are NON-ENUMERABLE, so
# Object.keys() reports an empty object and the API looks absent. Earlier
# revisions of this feature shipped a signpost, then a connect() call that
# cannot reach Buy at all. Assert the API BY NAME so a regression to either is
# caught rather than passing on "a button exists".
#
# What is still genuinely blocked, pinned by the last test: navigating to
# chrome-extension://.../popup.html. Chrome refuses it (the resource is not
# web-accessible), so a link there would silently land the player on
# chrome-error://chromewebdata/.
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

  test "the button calls Phantom's real onramp API with mainnet USDC" do
    phantom!
    log_in_as @user
    get_account
    assert_response :success

    # THE POINT OF THE FEATURE. window.phantom.app.buy() issues
    # phantom_deep_link_onramp and Phantom opens its Buy form. Earlier revisions
    # called connect(), which cannot reach Buy at all — so assert the API by
    # name, not merely that a button exists.
    assert_select "button[data-phantom-open-button]", count: 1
    assert_includes response.body, "window.phantom && window.phantom.app"
    # request(), not buy(): buy() never returns its inner request, so the
    # rejection escapes as Uncaught (in promise) and no .catch can see it.
    # That is how a real "isn't implemented" failure reached the console
    # while the card showed the user nothing.
    assert_includes response.body, "method: 'phantom_deep_link_onramp'"
    refute_includes response.body, "app.buy(",
                    "buy() swallows its own rejection — call request() directly"
  end

  test "the buy token is mainnet USDC, never the devnet mint" do
    phantom!
    log_in_as @user
    get_account
    assert_response :success

    # Phantom's fiat onramp sells REAL USDC; there is no devnet fiat rail. This
    # desk's Solana::Config::USDC_MINT is a devnet test mint, and shipping that
    # would name a token the onramp cannot sell — a failure that would only
    # show up in a real wallet, never in a test that just checked "a mint is
    # present". So pin the mainnet mint AND pin that the config one is absent.
    assert_includes response.body,
      "solana:101/address:EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"
    refute_includes response.body, Solana::Config::USDC_MINT,
                    "the devnet mint must never reach Phantom's onramp"
  end

  test "the button degrades with a message when Phantom cannot be reached" do
    phantom!
    log_in_as @user
    get_account
    assert_response :success

    # buy() needs the extension in THIS browser. When it is absent the card has
    # to say so rather than appear inert — the steps below are that reader's
    # actual route.
    assert_select "[data-phantom-open-error]", count: 1
    assert_match(/no Phantom that can open its Buy screen/, response.body)
    # And the refusal path: Phantom answering "isn't implemented" must become a
    # sentence about what to do, not an RPC string.
    assert_match(/isn't implemented\|not implemented/, response.body)
    assert_match(/cannot open its Buy screen from a website/, response.body)
    assert_match(/Click the .*Phantom icon/m, response.body,
                 "the steps must remain — they serve the no-extension reader")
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
                                      .find { |v| v.to_s.include?("openPhantom") }
    assert x_data, "the card's x-data should survive parsing intact"

    # The TAIL of the object — present only if the attribute was never
    # truncated. It must name the LAST member, not any member: a quote halfway
    # through would still leave the earlier ones intact and this green.
    assert_includes x_data, "openPhantomBuy",
                    "x-data truncated before openPhantomBuy"
    assert_includes x_data, "phantom_deep_link_onramp",
                    "x-data truncated inside openPhantomBuy"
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

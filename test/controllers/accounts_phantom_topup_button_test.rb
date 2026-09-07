require "test_helper"

# Component coverage for the shared "Top up in Phantom" button on /account
# (ui-only) and the card it opens, modals/_phantom_topup.
#
# THE POINT OF THIS FILE. The button is a SIGNPOST, not a link — a web page
# cannot open the Phantom extension popup (Chrome blocks navigation to a
# non-web-accessible chrome-extension:// resource, and Phantom's manifest does
# not publish popup.html; measured 2026-09-06 against Phantom 26.28.1). The
# obvious "improvement" to this feature is therefore to turn it into a direct
# link, which would silently land the player on chrome-error://chromewebdata/.
# The last test here pins that: no chrome-extension:// URL may appear in the
# rendered card. It is the regression this feature is most likely to suffer.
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

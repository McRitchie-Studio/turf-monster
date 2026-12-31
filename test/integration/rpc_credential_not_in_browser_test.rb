require "test_helper"
require "support/reserve_fixtures"

# OPSEC — the browser must never receive a CREDENTIAL-BEARING RPC URL.
#
# THE BUG (pre-existing; surfaced in the Carl+Jasper review of
# require-solana-rpc-in-production). Six browser-facing surfaces emitted
# `Solana::Config::RPC_URL` — the SERVER's RPC endpoint — verbatim into the
# response body:
#
#   app/views/layouts/application.html.erb      body[data-solana-rpc-url]
#   app/views/layouts/modal_preview.html.erb    body[data-solana-rpc-url]
#   app/views/admin/pending_transactions/…      #cosign-config[data-rpc-url]
#   app/controllers/admin/vault_state_controller.rb   -> @rpc_url -> same div
#   app/controllers/admin/vault_init_controller.rb    -> @rpc_url -> same div
#   app/controllers/proof_of_reserves_controller.rb   -> @page_config[:rpc_url]
#
# FIVE OF THEM ARE GUARDED BELOW; the sixth stopped existing. layouts/modal_preview
# was deleted on 2026-09-09 with the /admin/modals/preview seam it served, so its
# guard went with it rather than being rehomed — a surface that cannot render
# cannot leak, and a test kept pointing at a deleted layout would only assert
# that the deletion happened. The list above is left INTACT because it is the
# incident's record: it says what the audit found, and shrinking it would make
# the count in the sentence above it wrong.
#
# On the mainnet app that constant is a paid provider endpoint carrying an
# `api-key` query param, so every page load shipped a provider credential to
# every browser — and proof-of-reserves is UNAUTHENTICATED and additionally
# renders the value as visible page text. The tell that the codebase already
# knew: lib/tasks/solana.rake and lib/tasks/solana_preflight.rake both redact
# `api-key=…` before printing the same constant to a TERMINAL.
#
# HOW THIS TEST WORKS. The real secret is never written down anywhere. The
# suite substitutes a provider-SHAPED but entirely fake endpoint for
# Solana::Config::RPC_URL and asserts that neither it nor ANY RPC URL reaches
# the response.
#
# NO SURFACE EMITS AN ENDPOINT ANY MORE (turf-admin-pause-server-broadcast).
# These tests used to demand a non-blank, credential-free URL on each surface,
# because the page's own transaction flow needed one. The last two such pages
# (admin vault state and vault init) now hand the signed wire to the server,
# so the resolver that chose that URL (`Solana::Config.public_rpc_url`) and its
# predicate are deleted. A URL that is never emitted cannot carry a credential.
class RpcCredentialNotInBrowserTest < ActionDispatch::IntegrationTest
  # Deliberately fake. Its only job is to be conspicuous if it escapes.
  SENTINEL  = "TEST-SENTINEL-NOT-A-REAL-KEY-0000".freeze
  KEYED_RPC = "https://mainnet.helius-rpc.com/?api-key=#{SENTINEL}".freeze

  # RPC_URL is a LOAD-TIME constant (deliberately — see the OPSEC-012 comment
  # in config.rb, and the constant-form pin in config_rpc_required_test.rb), so
  # swapping the constant is the only way to put a credentialed value on the
  # server side. Rails parallelizes by FORK, so this never crosses workers.
  def with_keyed_rpc_url
    previous = Solana::Config::RPC_URL
    Solana::Config.send(:remove_const, :RPC_URL)
    Solana::Config.const_set(:RPC_URL, KEYED_RPC)
    yield
  ensure
    Solana::Config.send(:remove_const, :RPC_URL)
    Solana::Config.const_set(:RPC_URL, previous)
  end

  def body_data_solana_rpc_url(body)
    body[/<body[^>]*\sdata-solana-rpc-url="([^"]*)"/, 1]
  end

  def cosign_config_rpc_url(body)
    body[/id="cosign-config"[^>]*\sdata-rpc-url="([^"]*)"/, 1]
  end

  # The two admin vault pages render the live VaultState. FakeVault's default
  # state omits :signers / :threshold (the views call .length on them), so seed
  # a complete one here rather than widen the shared double for every suite.
  def fake_vault_with_state
    vault = FakeVault.new
    vault.vault_state = {
      pda:                "vault-pda",
      threshold:          2,
      signers:            Solana::Config::MULTISIG_SIGNERS,
      paused:             false,
      usdc_mint:          Solana::Config::USDC_MINT,
      usdt_mint:          Solana::Config::USDT_MINT,
      vault_usdc:         "11111111111111111111111111111111",
      vault_usdt:         "11111111111111111111111111111111",
      treasury_authority: "11111111111111111111111111111111",
      accepted_currencies: []
    }
    vault
  end

  # --- the standing guard, for surfaces this sweep does not visit ---

  # The request tests above can only assert about pages they GET. This one
  # holds for a view that does not exist yet: no ERB template, and no shipped
  # JavaScript, may name the SERVER's RPC constant at all. Views and
  # app/javascript are unambiguously browser-facing, so the ban is total there
  # — unlike controllers and services, which use `Solana::Config::RPC_URL`
  # legitimately and constantly (that is the whole point of having two).
  test "no view or client script names the server RPC constant" do
    root = Rails.root
    offenders = Dir[root.join("app/views/**/*.erb"), root.join("app/javascript/**/*.js")].select do |path|
      File.read(path).include?("Config::RPC_URL")
    end

    assert_empty offenders.map { |path| Pathname.new(path).relative_path_from(root).to_s },
      "these browser-facing files name Solana::Config::RPC_URL — the SERVER endpoint, " \
      "which carries the provider api-key on mainnet. No page is handed an RPC endpoint: " \
      "relay through the server (Solana::SignedRelay, Solana::OperatorRelay)."
  end

  # --- the application layout: EVERY page, logged in or out ---

  # THE LAYOUT HANDS THE BROWSER NO RPC URL AT ALL, since
  # turf-wallet-flows-server-broadcast. This test used to demand a non-blank,
  # non-credentialed value here, because the client transaction flows needed
  # one. They no longer exist. The value it
  # demanded was, on mainnet, the public cluster endpoint, which answers 403 to
  # a browser, so every flow that used it failed. The server broadcasts and
  # confirms now (Solana::SignedRelay), and a URL that is never emitted cannot
  # carry a credential. test/integration/no_browser_rpc_guard_test.rb holds the
  # wider rule.
  test "the application layout hands the browser no RPC URL at all" do
    with_keyed_rpc_url do
      get contests_path
      assert_response :success
      assert_no_match(/#{Regexp.escape(SENTINEL)}/, response.body,
        "layouts/application: the server's api-keyed RPC URL reached the browser response body")
      assert_nil body_data_solana_rpc_url(response.body),
        "layouts/application: data-solana-rpc-url is back on <body>. No page makes a Solana RPC call; "         "the server relays and confirms."
    end
  end

  test "a LOGGED-OUT visitor never receives the credentialed RPC URL" do
    with_keyed_rpc_url do
      get contests_path
      assert_response :success
      assert_no_match(/#{Regexp.escape(SENTINEL)}/, response.body,
        "an unauthenticated page load shipped the provider credential")
    end
  end

  # --- proof-of-reserves: PUBLIC. The server reads; the browser gets no endpoint ---

  # The page used to hand its controller an endpoint and print it as text. It
  # now reads on the SERVER through the keyed provider, so the risk moved: the
  # provider's own error text can carry its URL. This renders the page while
  # the read fails with exactly such a message.
  test "the PUBLIC proof-of-reserves page hands the browser no RPC URL, even when the keyed read fails" do
    contests(:one).update_columns(onchain_contest_id: "4Nd1mBQtrMJVYVfKf2PJy9NZUZdTAsp7D4xWLs4gDB4T")
    failing = ReserveFixtures::Client.new(raises: Solana::Client::RpcError.new("Network error: #{KEYED_RPC} refused"))
    logged = []

    with_keyed_rpc_url do
      Solana::Config.stub(:client, failing) do
        ErrorLog.stub(:capture!, ->(error) { logged << error.message }) do
          get proof_of_reserves_path
        end
      end
    end

    assert_response :success
    assert_no_match(/#{Regexp.escape(SENTINEL)}/, response.body, "the provider credential reached the public page")
    # The layout hands over no endpoint either (guarded above); this is about
    # what the PAGE itself hands over.
    page = css_select('[data-test="proof-of-reserves"][data-reserves-status="unavailable"]').first
    assert page, "the page did not render its unavailable state"
    assert_no_match(/helius|rpc-url|api\.(?:mainnet-beta|devnet|testnet)\.solana\.com/i, page.to_html,
                    "the page names an RPC endpoint; the browser reads nothing and needs none")
    assert_equal 1, logged.length, "CONTROL: the keyed read ran and failed"
    assert_no_match(/#{Regexp.escape(SENTINEL)}/, logged.first, "the ErrorLog carries the provider credential")
  end

  # --- the three admin cosign surfaces ---

  # This surface no longer hands the browser an RPC URL AT ALL, and that is a
  # deliberate strengthening rather than a way around the old non-blank demand.
  #
  # Read clause (2) of that helper first: it refuses a surface that emits
  # nothing, because "deleting the attribute entirely would satisfy (1) while
  # breaking every client-side transaction." That reasoning is exactly right for
  # the other five surfaces, which still build and send transactions in the
  # browser. It stopped applying HERE on 2026-09-05, when the cosign page handed
  # its broadcast to the server (Admin::PendingTransactionsController#broadcast
  # → Solana::Vault#simulate_and_broadcast). This page's browser now signs with
  # Phantom and POSTs the wire back; it never opens a Connection, so there is no
  # client RPC path left to break.
  #
  # So the invariant tightens instead of loosening: a URL that is never emitted
  # cannot carry a credential. Asserting the ABSENCE is what pins the new
  # architecture — if someone reintroduces a browser-side broadcast here, they
  # have to reintroduce the RPC handle, and this test fails and sends them back
  # to read why it went away.
  #
  # The sentinel check is kept verbatim: it is the original security property
  # and it must hold no matter how the page is built.
  test "the admin pending-transactions page hands the browser no RPC URL at all" do
    log_in_as(users(:alex))
    with_keyed_rpc_url do
      get admin_pending_transactions_path
      assert_response :success

      assert_no_match(/#{Regexp.escape(SENTINEL)}/, response.body,
        "admin/pending_transactions: the server's api-keyed RPC URL reached the browser response body")

      assert_nil cosign_config_rpc_url(response.body),
        "admin/pending_transactions: an RPC URL is back in the page — this surface broadcasts " \
        "server-side and must not hand the browser an endpoint (see #broadcast)"
      assert_no_match(/id="cosign-config"/, response.body,
        "admin/pending_transactions: #cosign-config is back; the server owns this broadcast now")
    end
  end

  # THE LAST TWO BROWSER BROADCASTERS, until turf-admin-pause-server-broadcast.
  # Both pages took `@rpc_url` into #cosign-config and sent from the operator's
  # browser. The server sends now (Solana::OperatorRelay), so they are held to
  # the same rule as every other surface: no endpoint, and no element for one.
  def assert_admin_page_hands_over_no_rpc(surface)
    assert_response :success
    assert_no_match(/#{Regexp.escape(SENTINEL)}/, response.body,
      "#{surface}: the server's api-keyed RPC URL reached the browser response body")
    assert_nil cosign_config_rpc_url(response.body), "#{surface}: an RPC URL is back in the page"
    assert_no_match(/id="cosign-config"|data-rpc-url|api\.(?:mainnet-beta|devnet|testnet)\.solana\.com/, response.body,
      "#{surface}: the page names an RPC endpoint; the server owns this broadcast now")
  end

  test "the admin vault-state page hands the browser no RPC URL at all" do
    log_in_as(users(:alex))
    with_keyed_rpc_url do
      [false, true].each do |paused|
        vault = fake_vault_with_state
        state = vault.read_vault_state.merge(paused: paused)
        vault.define_singleton_method(:read_vault_state) { |**| state }
        Solana::Vault.stub :new, vault do
          get admin_vault_state_path
        end
        assert_admin_page_hands_over_no_rpc("admin/vault_state (paused: #{paused})")
        assert_match(/id="operator-relay-panel"/, response.body, "the send-state panel is missing")
      end
    end
  end

  test "the admin vault-init page hands the browser no RPC URL at all" do
    log_in_as(users(:alex))
    with_keyed_rpc_url do
      uninitialized = FakeVault.new
      uninitialized.define_singleton_method(:read_vault_state) { |**| nil }
      [fake_vault_with_state, uninitialized].each do |vault|
        Solana::Vault.stub :new, vault do
          get admin_vault_init_path
        end
        assert_admin_page_hands_over_no_rpc("admin/vault_init")
      end
    end
  end
end

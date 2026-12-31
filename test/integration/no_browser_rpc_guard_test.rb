require "test_helper"

# THE GUARD: no page hands a browser a Solana RPC endpoint, and no browser
# code makes a Solana RPC call.
#
# THE DEFECT IT STANDS AGAINST. The layout put `data-solana-rpc-url` on every
# <body>, and the wallet flows built a web3.js Connection on it. On mainnet
# that value was https://api.mainnet-beta.solana.com (SOLANA_PUBLIC_RPC_URL was
# unset, so Solana::Config.public_rpc_url fell back to the cluster's public
# endpoint), and that endpoint answers 403 to any request that carries an
# `Origin` header. Every browser-side call failed:
#
#   * the Phantom cash-out was signed by the player and by the house, claimed,
#     and never broadcast;
#   * a desktop or Phantom rename was signed and never broadcast;
#   * a Solflare or Backpack rename landed on chain while the page polled the
#     same wall for sixty seconds and the app never finalized it.
#
# There is no browser-safe mainnet endpoint to fall back to, and the keyed
# provider URL must never be rendered. So the browser makes no RPC call: the
# server relays and confirms (Solana::SignedRelay for a player's wallet,
# Solana::OperatorRelay for the operator's vault actions). Three tiers hold
# that:
#
#   1. source  nothing browser-facing names an RPC endpoint or an RPC call
#   2. render  no rendered page carries one, even with a keyed server URL
#   3. browser e2e/rpc_url_public.spec.js, e2e/username_rename_callback_
#              registration.spec.js, e2e/offramp_house_pays_fee.spec.js and
#              e2e/admin_vault_server_broadcast.spec.js answer 403 to any
#              JSON-RPC request with an Origin and assert that none was made
#
# NO EXCEPTION. Until turf-admin-pause-server-broadcast this file named four
# admin files that were allowed to hold an endpoint: the vault-state page
# (pause, unpause), the vault-init page and their controllers. Those pages
# sent from the operator's browser, so on mainnet the EMERGENCY PAUSE was
# signed and never sent. They relay through the server now, the allowance is
# gone, and so is the resolver that fed it (Solana::Config.public_rpc_url and
# SOLANA_PUBLIC_RPC_URL).
class NoBrowserRpcGuardTest < ActionDispatch::IntegrationTest
  ROOT = Rails.root

  # An RPC endpoint handed to a page, or an RPC call made from one.
  BROWSER_RPC = %r{
    solanaRpcUrl | solana-rpc-url | data-rpc-url | public_rpc_url | Config::RPC_URL |
    clusterApiUrl |
    new\s+(?:window\.)?(?:solanaWeb3\.)?Connection\( |
    \.sendRawTransaction\( | \.sendTransaction\( | \.confirmTransaction\( |
    \.getLatestBlockhash\( | \.getSignatureStatus(?:es)?\( |
    ['"`](?:getSignatureStatuses|sendTransaction|getLatestBlockhash|simulateTransaction)['"`] |
    api\.(?:mainnet-beta|devnet|testnet)\.solana\.com
  }x

  def relative(path)
    Pathname.new(path).relative_path_from(ROOT).to_s
  end

  # The code of a browser-facing file, without its comments. The comments in
  # these files explain the old browser broadcast at length, by name; a guard
  # that read them would fail on the explanation of why it exists.
  def code_of(path)
    source = File.read(path)
    source = source.gsub(/<%#.*?%>/m, "") if path.end_with?(".erb")
    in_ruby = path.end_with?(".rb", ".rake")
    source.lines.reject do |line|
      stripped = line.strip
      in_ruby = true if stripped.start_with?("<%") && !stripped.include?("%>")
      comment = stripped.start_with?("//", "*", "/*") || (in_ruby && stripped.start_with?("#"))
      in_ruby = false if stripped.include?("%>") && !path.end_with?(".rb", ".rake")
      comment
    end.join
  end

  def browser_facing_files
    Dir[ROOT.join("app/views/**/*.erb"), ROOT.join("app/javascript/**/*.js")].sort
  end

  # ── 1. source ────────────────────────────────────────────────────────────

  test "no view and no client script names an RPC endpoint or makes an RPC call" do
    offenders = browser_facing_files.filter_map do |path|
      # debug_logger.js WRAPS web3.js's own Connection methods to log them. It
      # names them to patch them and calls none: with no Connection built
      # anywhere, its wrappers never run.
      next if relative(path) == "app/javascript/debug_logger.js"

      hit = code_of(path)[BROWSER_RPC]
      "#{relative(path)}: #{hit}" if hit
    end

    assert_empty offenders,
      "browser-facing code is reaching for a Solana RPC endpoint again. On mainnet the public endpoint " \
      "answers 403 to a browser and the keyed one must never be rendered. Relay through the server " \
      "(Solana::SignedRelay; see accounts#relay_username, cdp/offramp_sends#cosign and " \
      "Admin::OperatorRelayActions). This guard allows no exception."
  end

  test "CONTROL: the scan sees a browser broadcast when one is there" do
    # Without this, a scan that matched nothing anywhere would pass the test
    # above. These are the lines the two admin pages held until they moved to
    # the server relay.
    Tempfile.create(["probe", ".html.erb"]) do |file|
      file.write(<<~ERB)
        <div id="cosign-config" data-rpc-url="<%= @rpc_url %>"></div>
        <script>
          var connection = new solanaWeb3.Connection(rpcUrl);
          var signature = await connection.sendRawTransaction(signedWire);
        </script>
      ERB
      file.flush
      assert_match BROWSER_RPC, code_of(file.path)
    end
    ["var s = await connection.sendRawTransaction(wire);", "await connection.confirmTransaction(sig, 'confirmed');",
     "fetch('https://api.mainnet-beta.solana.com')", "document.body.dataset.solanaRpcUrl"].each do |line|
      assert_match BROWSER_RPC, line
    end
  end

  test "CONTROL: the scan ignores comments and reads code" do
    Tempfile.create(["probe", ".js"]) do |file|
      file.write("// new solanaWeb3.Connection(url) used to live here\nvar x = 1;\n")
      file.flush
      assert_nil code_of(file.path)[BROWSER_RPC]

      file.write("var c = new solanaWeb3.Connection(url);\n")
      file.flush
      assert code_of(file.path)[BROWSER_RPC]
    end
  end

  test "nothing in the app asks for a browser RPC URL, and nothing reads SOLANA_PUBLIC_RPC_URL" do
    askers = Dir[ROOT.join("{app,lib,config}/**/*.{rb,erb,js,rake}")].select do |path|
      # `public_rpc_url` was the one method that yielded a browser endpoint,
      # and `@rpc_url` in a template is how a controller handed one over.
      # (Solana::Client's own @rpc_url is the server's, in a gem, and never
      # rendered: the render tier below holds that.)
      pattern = path.end_with?(".erb") ? /public_rpc_url|@rpc_url|SOLANA_PUBLIC_RPC_URL/ : /public_rpc_url|SOLANA_PUBLIC_RPC_URL/
      code_of(path).match?(pattern)
    end

    assert_empty askers.map { |path| relative(path) },
      "a file asks for an RPC endpoint to hand a browser. There is none to hand over, on purpose."
    assert_not Solana::Config.respond_to?(:public_rpc_url), "Solana::Config.public_rpc_url is back"
  end

  # ── 2. render ────────────────────────────────────────────────────────────

  SENTINEL  = "TEST-SENTINEL-NOT-A-REAL-KEY-0000".freeze
  KEYED_RPC = "https://mainnet.helius-rpc.com/?api-key=#{SENTINEL}".freeze

  # Every endpoint a page could be handed: the cluster's public ones, the
  # server's own, and whatever SOLANA_PUBLIC_RPC_URL names.
  def assert_no_rpc_endpoint(body, surface)
    assert_no_match(/data-solana-rpc-url|data-rpc-url/, body, "#{surface}: an RPC URL attribute is in the page")
    assert_no_match(/api\.(?:mainnet-beta|devnet|testnet)\.solana\.com/, body,
                    "#{surface}: the page names a cluster RPC endpoint")
    assert_no_match(/#{Regexp.escape(SENTINEL)}|helius-rpc|browser-rpc\.example/, body,
                    "#{surface}: the server's or the configured browser RPC URL reached the page")
  end

  def with_rpc_urls
    previous = Solana::Config::RPC_URL
    previous_public = ENV["SOLANA_PUBLIC_RPC_URL"]
    Solana::Config.send(:remove_const, :RPC_URL)
    Solana::Config.const_set(:RPC_URL, KEYED_RPC)
    # The variable that used to name a browser endpoint is read by nothing
    # now. Set anyway: a value someone leaves in the environment is not
    # rendered either.
    ENV["SOLANA_PUBLIC_RPC_URL"] = "https://browser-rpc.example"
    yield
  ensure
    Solana::Config.send(:remove_const, :RPC_URL)
    Solana::Config.const_set(:RPC_URL, previous)
    previous_public.nil? ? ENV.delete("SOLANA_PUBLIC_RPC_URL") : ENV["SOLANA_PUBLIC_RPC_URL"] = previous_public
  end

  def get_page(path)
    get path
    follow_redirect! while response.redirect?
    assert_response :success, "#{path} did not render"
    response.body
  end

  SIGNED_OUT_PAGES = %w[/ /contests /proof-of-reserves /auth/phantom/callback /contract].freeze

  test "no signed-out page carries an RPC endpoint, with a keyed server URL configured" do
    with_rpc_urls do
      SIGNED_OUT_PAGES.each { |path| assert_no_rpc_endpoint(get_page(path), "signed-out #{path}") }
    end
  end

  test "no signed-in wallet page carries an RPC endpoint" do
    user = users(:sam) # holds a self-custody wallet: the rename and cash-out pages render their flows
    log_in_as user
    with_rpc_urls do
      ["/account", "/wallet", "/contests", "/"].each do |path|
        assert_no_rpc_endpoint(get_page(path), "signed-in #{path}")
      end
    end
  end

  test "no admin vault page carries an RPC endpoint, with a keyed server URL configured" do
    log_in_as users(:alex)
    state = { pda: "vault-pda", threshold: 2, signers: Solana::Config::MULTISIG_SIGNERS, paused: false,
              usdc_mint: Solana::Config::USDC_MINT, usdt_mint: Solana::Config::USDT_MINT,
              vault_usdc: "11111111111111111111111111111111", vault_usdt: "11111111111111111111111111111111",
              treasury_authority: "11111111111111111111111111111111", accepted_currencies: [] }
    with_rpc_urls do
      [state, state.merge(paused: true), nil].each do |vault_state|
        vault = FakeVault.new
        vault.define_singleton_method(:read_vault_state) { |**| vault_state }
        Solana::Vault.stub :new, vault do
          %w[/admin/vault_state /admin/vault_init].each do |path|
            assert_no_rpc_endpoint(get_page(path), "admin #{path} (#{vault_state ? "paused: #{vault_state[:paused]}" : 'uninitialized'})")
          end
        end
      end
    end
  end

  test "the rename endpoints answer with no RPC endpoint in them" do
    user = users(:sam)
    user.update_columns(contest_entered: true)
    log_in_as user
    client = RelayStubClient.new
    client.status = Solana::Client::RpcError.new("HTTP 503 from #{KEYED_RPC}")

    with_rpc_urls do
      Solana::Config.stub :client, client do
        post update_username_account_path, params: { value: "guardname" }, as: :json
        assert_response :success, response.body
        token = response.parsed_body["token"]
        assert_no_rpc_endpoint(response.body, "update_username")

        post relay_username_account_path, params: { token: token, signature: response.parsed_body["challenge"] }, as: :json
        assert_no_rpc_endpoint(response.body, "relay_username")

        post username_status_account_path, params: { token: token }, as: :json
        assert_response :success
        assert_no_rpc_endpoint(response.body, "username_status")
      end
    end
  end
end

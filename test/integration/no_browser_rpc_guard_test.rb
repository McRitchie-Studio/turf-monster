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
# server relays and confirms (Solana::SignedRelay). Three tiers hold that:
#
#   1. source  nothing browser-facing names an RPC endpoint or an RPC call
#   2. render  no rendered page carries one, even with a keyed server URL
#   3. browser e2e/rpc_url_public.spec.js, e2e/username_rename_callback_
#              registration.spec.js and e2e/offramp_house_pays_fee.spec.js
#              answer 403 to any JSON-RPC request with an Origin and assert
#              that none was made
class NoBrowserRpcGuardTest < ActionDispatch::IntegrationTest
  ROOT = Rails.root

  # THE REMAINING BROWSER BROADCASTERS, named so the list can only shrink.
  #
  # Two ADMIN pages still take `@rpc_url` and call sendRawTransaction from the
  # operator's browser. They fail on mainnet for the same reason the player
  # flows did. They are operator-only, multi-signature governance actions
  # (the one-time vault initialize, and the vault pause and unpause), and
  # moving their broadcast to the server is its own change with its own
  # review. Until then they are the ONLY files allowed to name an endpoint.
  # Deleting an entry needs no other edit here; adding one should not pass
  # review.
  ADMIN_BROWSER_BROADCAST = %w[
    app/views/admin/vault_state/show.html.erb
    app/views/admin/vault_init/show.html.erb
    app/controllers/admin/vault_state_controller.rb
    app/controllers/admin/vault_init_controller.rb
  ].freeze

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
    in_ruby = path.end_with?(".rb")
    source.lines.reject do |line|
      stripped = line.strip
      in_ruby = true if stripped.start_with?("<%") && !stripped.include?("%>")
      comment = stripped.start_with?("//", "*", "/*") || (in_ruby && stripped.start_with?("#"))
      in_ruby = false if stripped.include?("%>") && !path.end_with?(".rb")
      comment
    end.join
  end

  def browser_facing_files
    Dir[ROOT.join("app/views/**/*.erb"), ROOT.join("app/javascript/**/*.js")].sort
  end

  # ── 1. source ────────────────────────────────────────────────────────────

  test "no view and no client script names an RPC endpoint or makes an RPC call" do
    offenders = browser_facing_files.filter_map do |path|
      next if ADMIN_BROWSER_BROADCAST.include?(relative(path))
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
      "(Solana::SignedRelay; see accounts#relay_username and cdp/offramp_sends#cosign)."
  end

  test "CONTROL: the scan sees the browser broadcast in the files it is told to skip" do
    # Without this, a scan that matched nothing anywhere would pass the test
    # above. The two admin views still hold exactly what it hunts for.
    views = ADMIN_BROWSER_BROADCAST.select { |file| file.end_with?(".erb") }
    assert_equal 2, views.length
    views.each do |file|
      assert_match BROWSER_RPC, code_of(ROOT.join(file).to_s), "#{file} no longer broadcasts from the browser: remove it from the list"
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

  test "only the named admin files ask the server for a browser RPC URL" do
    askers = Dir[ROOT.join("app/**/*.{rb,erb,js}")].select do |path|
      next false if relative(path) == "app/services/solana/config.rb" # defines it

      # `public_rpc_url` is the one method that yields a browser endpoint.
      # (Solana::Client's own @rpc_url is the server's, and never rendered:
      # the render tier below holds that.)
      code_of(path).match?(path.end_with?(".erb") ? /public_rpc_url|@rpc_url/ : /public_rpc_url/)
    end

    assert_equal ADMIN_BROWSER_BROADCAST.sort, askers.map { |path| relative(path) }.sort,
      "the set of files that hand a page an RPC URL changed. It may only shrink."
    assert ADMIN_BROWSER_BROADCAST.all? { |file| file.include?("/admin/") }, "and every one of them is an admin surface"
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
    # Even a browser endpoint someone provisions on purpose is not rendered:
    # nothing in a page would use it.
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

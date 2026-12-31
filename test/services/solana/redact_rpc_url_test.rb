require "test_helper"

# [unit] Solana::Config.redact_rpc_url, the redaction the solana:health and
# solana:preflight rakes and every logged RPC error go through.
#
# These three tests lived in test/services/solana/public_rpc_url_test.rb, which
# also held the browser-endpoint resolver (`public_rpc_url`,
# `credentialed_rpc_url?`). turf-admin-pause-server-broadcast deleted the
# resolver, because no page is handed an RPC endpoint any more
# (test/integration/no_browser_rpc_guard_test.rb holds that). The redaction is
# still what keeps a key out of a log line, so its tests stay.
#
# No real credential appears here. FAKE is an inert, obviously-fake token.
class Solana::RedactRpcUrlTest < ActiveSupport::TestCase
  FAKE = "FAKE0000000000000000000000000000".freeze

  CREDENTIALED = {
    "helius api-key query"   => "https://mainnet.helius-rpc.com/?api-key=#{FAKE}",
    "generic token query"    => "https://rpc.example.com/?token=#{FAKE}",
    "bare key query"         => "https://rpc.example.com/?key=#{FAKE}",
    "http basic userinfo"    => "https://user:secret@rpc.example.com",
    "alchemy path key"       => "https://solana-mainnet.g.alchemy.com/v2/#{FAKE}",
    "quicknode path key"     => "https://sleek.solana-mainnet.quiknode.pro/#{FAKE}/",
    "unparseable"            => "https://rpc.example.com/ not a url"
  }.freeze

  test "redact_rpc_url removes every credential shape" do
    CREDENTIALED.each do |shape, url|
      redacted = Solana::Config.redact_rpc_url(url)
      refute_includes redacted, FAKE, "#{shape}: the token survived redaction"
      refute_includes redacted, "secret", "#{shape}: the password survived redaction"
    end
  end

  test "redact_rpc_url leaves a credential-free endpoint legible" do
    assert_equal "https://api.devnet.solana.com",
                 Solana::Config.redact_rpc_url("https://api.devnet.solana.com")
    assert_equal "", Solana::Config.redact_rpc_url(nil)
  end

  # The param NAME is what tells an operator which variable to go fix, so it
  # must survive even though its value does not.
  test "redact_rpc_url keeps the query key and drops only the value" do
    redacted = Solana::Config.redact_rpc_url(CREDENTIALED["helius api-key query"])
    assert_includes redacted, "api-key=***"
    assert_includes redacted, "mainnet.helius-rpc.com"
  end
end

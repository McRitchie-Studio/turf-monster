require "test_helper"

# [unit] Usernames::RenameReconcileJob: the scheduled path that finalizes a
# rename nobody came back for.
class Usernames::RenameReconcileJobTest < ActiveJob::TestCase
  include RenameWires

  test "it finalizes a landed rename with no request from the user" do
    client = RelayStubClient.new
    user, = wallet_user
    row = Usernames::Rename.new(client: client).prepare!(user: user, username: "sweptname")
    client.status = RelayStubClient::CONFIRMED

    Solana::Config.stub :client, client do
      Usernames::RenameReconcileJob.perform_now
    end

    assert_equal "sweptname", user.reload.username
    assert_equal "confirmed", row.reload.status
    assert_equal 0, client.count(:send_transaction), "the job sends nothing"
  end

  test "it is on the schedule, as an ActiveJob" do
    entry = YAML.load_file(Rails.root.join("config/schedule.yml")).fetch("username_rename_reconcile")

    assert_equal "Usernames::RenameReconcileJob", entry["class"]
    assert_equal true, entry["active_job"], "without it sidekiq-cron enqueues a job Sidekiq cannot run"
    assert Fugit.parse_cron(entry["cron"]), "the cron expression must parse"
  end
end

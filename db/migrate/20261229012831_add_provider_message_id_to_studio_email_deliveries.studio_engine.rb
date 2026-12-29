# This migration comes from studio_engine (originally 20261228120000)
# The provider's id for each sent row: what Resend answers a send with
# (resend's mailer sets mail.message_id = resp[:id]), and what its webhooks name
# as data.email_id. With it a host can match a bounce or complaint event to the
# delivery row that caused it (hub card track-sign-in-email-bounces).
#
#   provider_message_id  string  nullable. Unsent rows, rows sent before this
#                                column, and capture-mode rows hold NULL.
#                                Indexed: the webhook looks rows up by it.
#
# A host without studio_email_deliveries is skipped, and every add is
# if_not_exists, so a second run changes nothing. Until a host runs this,
# Studio::EmailDelivery#deliver_now! sees no column and still marks rows sent.
#
# The down drops the column and its index. The name is the engine's own; no
# consumer had it when this shipped (mcritchie-studio, turf-monster,
# mcritchie-industries, cyvasse, moms-app and commercial-welding checked
# 2026-12-28), so a drop removes only what this migration added.
class AddProviderMessageIdToStudioEmailDeliveries < ActiveRecord::Migration[7.2]
  TABLE = :studio_email_deliveries

  def up
    return unless table_exists?(TABLE)

    add_column TABLE, :provider_message_id, :string, if_not_exists: true
    add_index TABLE, :provider_message_id, if_not_exists: true
  end

  def down
    return unless table_exists?(TABLE)

    remove_index TABLE, :provider_message_id, if_exists: true
    remove_column TABLE, :provider_message_id, if_exists: true
  end
end

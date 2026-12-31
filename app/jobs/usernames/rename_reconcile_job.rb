module Usernames
  # Settles every open self-custody rename from the chain (Usernames::Rename).
  #
  # WHY IT EXISTS. A rename is finalized by the request that follows the
  # wallet's signature. When that request never comes (the tab closed, the
  # phone slept, the wallet sent the transaction itself and never returned),
  # the name is changed on chain and unchanged in the database. This sweep is
  # the path that needs nobody: a rename that landed is verified and written,
  # one that failed or expired is closed.
  #
  # Reads only. It holds no key and sends nothing, so a retried run can do no
  # harm. It costs zero RPC calls when no rename is open. It does not pay the
  # first-rename seed bonus: that is a server-signed grant and stays in the
  # user's own request (AccountsController#confirm_username), where the next
  # rename pays it.
  class RenameReconcileJob < ApplicationJob
    queue_as :default
    self.rpc_long_budget = :reconcile_sweep

    def perform
      counts = Usernames::Rename.sweep
      Rails.logger.info("[rename][sweep] #{counts.to_h}") if counts.any?
    end
  end
end

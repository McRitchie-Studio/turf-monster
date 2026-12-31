# THE HEIGHT THAT MAKES "CAN NO LONGER LAND" A FACT ABOUT THE CHAIN.
#
# A recent-blockhash transaction can land only while the cluster's block height
# is at or below its `lastValidBlockHeight`. Until now OnchainSendVerdict called
# a broadcast dead on the wall clock alone: no status five minutes after the
# send. Five minutes is a guess about how fast blocks are made. When the
# cluster is slow or halted the blockhash outlives it, and a rewind on that
# guess builds a second full-amount transfer while the first can still land.
#
# Each row that broadcasts now carries a CEILING on that height: the block
# height read after the wire was built, plus a blockhash's life
# (OnchainSendVerdict::BLOCKHASH_LIFETIME_BLOCKS). The wire's blockhash is at
# least as old as the read, so its true last valid height is at or below the
# ceiling. The verdict answers :never_landed only when the FINALIZED height is
# past it (send-verdict-needs-confirmed).
#
# Nullable, with no backfill: a row with no ceiling is given one the first time
# its fate is asked, and is never called dead before that.
class AddLastValidBlockHeightToBroadcastRows < ActiveRecord::Migration[8.1]
  def change
    add_column :cdp_ramp_transactions, :last_valid_block_height, :bigint
    add_column :pending_transactions, :last_valid_block_height, :bigint
    add_column :contests, :onchain_last_valid_block_height, :bigint
  end
end

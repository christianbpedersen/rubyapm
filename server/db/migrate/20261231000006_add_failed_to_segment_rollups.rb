# Calls in the segment that got an HTTP 5xx or no response. Only external
# segments report it; rows from older agents stay at 0.
# Renumbered from a shared version, so the column may already be there.
class AddFailedToSegmentRollups < ActiveRecord::Migration[8.0]
  def change
    add_column :segment_rollups, :failed, :bigint, null: false, default: 0, if_not_exists: true
  end
end

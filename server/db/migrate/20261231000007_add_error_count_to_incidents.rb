# Renumbered from a shared version, so the columns may already be there.
class AddErrorCountToIncidents < ActiveRecord::Migration[8.0]
  def change
    add_column :incidents, :error_fingerprint, :string, if_not_exists: true
    add_column :incidents, :last_breached_at, :datetime, if_not_exists: true
  end
end

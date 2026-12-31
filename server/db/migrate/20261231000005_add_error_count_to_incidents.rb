class AddErrorCountToIncidents < ActiveRecord::Migration[8.0]
  def change
    add_column :incidents, :error_fingerprint, :string
    add_column :incidents, :last_breached_at, :datetime
  end
end

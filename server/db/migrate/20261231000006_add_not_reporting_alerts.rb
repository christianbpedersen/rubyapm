# An app that stops sending payloads gets a "not reporting" incident.
class AddNotReportingAlerts < ActiveRecord::Migration[8.0]
  def up
    # Start of the app's current unbroken run of payloads.
    add_column :apps, :reporting_since, :datetime

    # Proof of when the server was running, see Heartbeat.
    create_table :heartbeats do |t|
      t.string :name, null: false
      t.datetime :since, null: false
      t.datetime :beat_at, null: false
    end
    add_index :heartbeats, :name, unique: true

    # New apps get this policy when they are created; existing ones get it here.
    execute <<~SQL
      INSERT INTO alert_policies (app_id, name, metric, comparison, threshold, window_minutes, min_samples, created_at, updated_at)
      SELECT id, 'App not reporting', 'not_reporting', 'above', 5, 5, 0, now() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc'
      FROM apps
    SQL
  end

  def down
    execute "DELETE FROM incidents WHERE alert_policy_id IN (SELECT id FROM alert_policies WHERE metric = 'not_reporting')"
    execute "DELETE FROM alert_policies WHERE metric = 'not_reporting'"
    drop_table :heartbeats
    remove_column :apps, :reporting_since
  end
end

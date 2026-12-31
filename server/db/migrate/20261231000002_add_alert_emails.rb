# These three 20261231 migrations once shared a version number, so a database
# may already have any of them: each only adds what is missing.
class AddAlertEmails < ActiveRecord::Migration[8.0]
  def up
    add_column :users, :alert_emails, :boolean, null: false, default: true, if_not_exists: true
    return if column_exists?(:incidents, :notified_via)

    # Which channels the last notification got through: "webhook", "email" or both.
    add_column :incidents, :notified_via, :string
    execute <<~SQL
      UPDATE incidents SET notified_via = 'webhook' FROM alert_policies p
      WHERE p.id = incidents.alert_policy_id AND p.webhook_url <> '' AND incidents.notify_error IS NULL
    SQL
  end

  def down
    remove_column :users, :alert_emails
    remove_column :incidents, :notified_via
  end
end

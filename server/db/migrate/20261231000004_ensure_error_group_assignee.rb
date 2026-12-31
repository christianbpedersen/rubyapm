# Three migrations once shared version 20261231000001. A database that ran
# create_error_events or add_alert_emails under it counts that version as done,
# so the assignee migration, which now holds it, never runs there.
class EnsureErrorGroupAssignee < ActiveRecord::Migration[8.0]
  def up
    add_reference :error_groups, :assignee, foreign_key: { to_table: :users, on_delete: :nullify }, if_not_exists: true
  end

  # The column belongs to AddAssigneeToErrorGroups, which removes it.
  def down
  end
end

# Who is working on an error group. The foreign key unassigns a user's groups
# however the user is deleted.
class AddAssigneeToErrorGroups < ActiveRecord::Migration[8.0]
  def up
    return if column_exists?(:error_groups, :assignee_id)

    add_reference :error_groups, :assignee, foreign_key: { to_table: :users, on_delete: :nullify }
  end

  def down
    remove_reference :error_groups, :assignee, foreign_key: { to_table: :users }
  end
end

# Who is working on an error group. The foreign key unassigns a user's groups
# however the user is deleted.
#
# This and the next two migrations once all had version 20261231000001, so a
# database may already have run any one of them: each skips what it finds done.
class AddAssigneeToErrorGroups < ActiveRecord::Migration[8.0]
  def change
    add_reference :error_groups, :assignee, foreign_key: { to_table: :users, on_delete: :nullify }, if_not_exists: true
  end
end

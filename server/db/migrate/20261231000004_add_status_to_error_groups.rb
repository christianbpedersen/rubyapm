# Error groups can be resolved or ignored (and reopened). The group carries its
# current status; every change is kept with who made it and when.
class AddStatusToErrorGroups < ActiveRecord::Migration[8.0]
  def change
    add_column :error_groups, :status, :string, null: false, default: "unresolved"
    add_check_constraint :error_groups, "status IN ('unresolved', 'resolved', 'ignored')", name: "error_groups_status_check"

    create_table :error_group_status_changes do |t|
      t.references :error_group, null: false, foreign_key: { on_delete: :cascade }
      t.references :user, foreign_key: { on_delete: :nullify }
      # Kept as text so the history still names people who were removed.
      t.string :user_name, null: false
      t.string :status, null: false
      t.datetime :created_at, null: false
    end
  end
end

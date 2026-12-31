# A resolved group that occurs again is reopened and marked as a regression.
# resolved_at tells a new occurrence from one that happened before the group was
# resolved and only arrived afterwards.
class AddRegressionToErrorGroups < ActiveRecord::Migration[8.0]
  def change
    add_column :error_groups, :resolved_at, :datetime
    add_column :error_groups, :regressed_at, :datetime
    add_column :error_groups, :regression_revision, :string

    reversible do |dir|
      dir.up do
        execute <<~SQL
          UPDATE error_groups SET resolved_at =
            (SELECT max(c.created_at) FROM error_group_status_changes c
             WHERE c.error_group_id = error_groups.id AND c.status = 'resolved')
          WHERE status = 'resolved'
        SQL
      end
    end
  end
end

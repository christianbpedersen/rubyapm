# The revisions a group was first and latest seen in. last_rev_at is when
# last_revision was seen, so late deliveries don't move it back. Existing
# groups stay blank: their revision was never recorded.
class AddReleasesToErrorGroups < ActiveRecord::Migration[8.0]
  def change
    add_column :error_groups, :first_revision, :string
    add_column :error_groups, :last_revision, :string
    add_column :error_groups, :last_rev_at, :datetime
    add_index :error_groups, [:app_id, :first_revision]
  end
end

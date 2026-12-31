# Like the host, the release and environment are properties of the agent's
# document. Events stored before this stay without them.
class AddReleaseToErrorEvents < ActiveRecord::Migration[8.0]
  def change
    add_column :error_events, :revision, :string
    add_column :error_events, :environment, :string
  end
end

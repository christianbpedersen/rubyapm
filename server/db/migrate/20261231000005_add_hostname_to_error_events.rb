# The host is a property of the agent's document, not of the event in it.
# Events stored before this stay without one.
class AddHostnameToErrorEvents < ActiveRecord::Migration[8.0]
  def change
    add_column :error_events, :hostname, :string
  end
end

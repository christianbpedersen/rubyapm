# Links an error event to the trace of the same request. Traces stored before
# this, and those from older agents, stay without an id.
class AddTransactionIdToTraces < ActiveRecord::Migration[8.0]
  def change
    add_column :traces, :transaction_id, :string
    add_index :traces, %i[app_id transaction_id], where: "transaction_id IS NOT NULL"
  end
end

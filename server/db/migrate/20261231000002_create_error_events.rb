# One row per error occurrence; `data` is the whole event as the agent sent it.
class CreateErrorEvents < ActiveRecord::Migration[8.0]
  def change
    create_table :error_events do |t|
      t.bigint :app_id, null: false
      t.string :event_id, null: false
      t.string :fingerprint, null: false
      t.datetime :ts, null: false
      t.jsonb :data, null: false
    end
    add_index :error_events, [:app_id, :event_id], unique: true
    add_index :error_events, [:app_id, :fingerprint, :ts]
    add_index :error_events, :ts
  end
end

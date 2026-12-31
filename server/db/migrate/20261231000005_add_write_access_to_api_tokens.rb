# API keys are read-only unless their owner asked for write access when
# creating them. Every existing key and token stays read-only.
class AddWriteAccessToApiTokens < ActiveRecord::Migration[8.0]
  def change
    add_column :api_tokens, :write_access, :boolean, null: false, default: false
  end
end

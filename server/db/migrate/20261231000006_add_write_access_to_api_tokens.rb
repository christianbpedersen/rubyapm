# API keys are read-only unless their owner asked for write access when
# creating them. Every existing key and token stays read-only.
# Renumbered from a shared version, so the column may already be there.
class AddWriteAccessToApiTokens < ActiveRecord::Migration[8.0]
  def change
    add_column :api_tokens, :write_access, :boolean, null: false, default: false, if_not_exists: true
  end
end

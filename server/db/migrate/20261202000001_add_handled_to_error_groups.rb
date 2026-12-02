# Exceptions the app caught and reported (e.g. to Sentry) without the
# request or job failing. A group stays handled only while every occurrence was.
class AddHandledToErrorGroups < ActiveRecord::Migration[8.0]
  def change
    add_column :error_groups, :handled, :boolean, null: false, default: false
  end
end

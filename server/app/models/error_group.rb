class ErrorGroup < ApplicationRecord
  STATUSES = %w[unresolved resolved ignored].freeze

  belongs_to :app
  belongs_to :assignee, class_name: "User", optional: true
  has_many :status_changes, class_name: "ErrorGroupStatusChange"

  # Records the change under +by+. Setting the status a group already has
  # (a double click, a stale page) changes and records nothing.
  def change_status!(new_status, by:)
    with_lock do
      next if status == new_status

      update!(status: new_status)
      status_changes.create!(status: new_status, user: by, user_name: by.display_name)
    end
  end
end

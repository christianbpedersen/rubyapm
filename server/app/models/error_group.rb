class ErrorGroup < ApplicationRecord
  STATUSES = %w[unresolved resolved ignored].freeze

  belongs_to :app
  belongs_to :assignee, class_name: "User", optional: true
  has_many :status_changes, class_name: "ErrorGroupStatusChange"

  # What the status history names when an occurrence, not a person, reopens a group.
  REOPENED_BY_OCCURRENCE = "a new occurrence".freeze

  # Records the change under +by+. Setting the status a group already has
  # (a double click, a stale page) changes and records nothing.
  def change_status!(new_status, by:)
    with_lock do
      next if status == new_status

      attrs = { status: new_status }
      # Resolving starts over: the next occurrence is a new regression.
      attrs.merge!(resolved_at: Time.current, regressed_at: nil, regression_revision: nil) if new_status == "resolved"
      update!(attrs)
      status_changes.create!(status: new_status, user: by, user_name: by.display_name)
    end
  end

  # Reopens a resolved group that occurred again at +at+. The caller must hold
  # the row lock.
  def regress!(at:, revision:)
    update!(status: "unresolved", regressed_at: at, regression_revision: revision)
    status_changes.create!(status: "unresolved", user_name: REOPENED_BY_OCCURRENCE)
  end

  def regressed?
    regressed_at.present?
  end

  # True for an occurrence that happened after the group was last resolved.
  def recurrence?(time)
    resolved_at.nil? || time > resolved_at
  end
end

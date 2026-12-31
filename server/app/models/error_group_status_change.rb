# One entry in an error group's history: who set which status, and when.
class ErrorGroupStatusChange < ApplicationRecord
  belongs_to :error_group
  belongs_to :user, optional: true
end

class ErrorGroup < ApplicationRecord
  belongs_to :app
  belongs_to :assignee, class_name: "User", optional: true
end

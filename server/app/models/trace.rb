class Trace < ApplicationRecord
  belongs_to :app

  # The agent's id for one request or job, or nil for anything else (older
  # agents send none).
  def self.normalize_transaction_id(value)
    value.downcase if value.is_a?(String) && value.valid_encoding? && value.match?(/\A\h{32}\z/)
  end
end

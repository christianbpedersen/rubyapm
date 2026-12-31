class Trace < ApplicationRecord
  belongs_to :app

  # A tree node's attrs, with failed external calls marked "failed". Agents
  # from 0.2.8 send the mark; for older ones it is read from what they do send:
  # a 5xx status, or a CONNECT segment, which is only recorded on failure.
  def self.node_attrs(name, category, attrs)
    return attrs unless category == "external"
    return attrs unless attrs&.dig("status").to_i >= 500 || name.end_with?("/CONNECT")

    (attrs || {}).merge("failed" => true)
  end
end

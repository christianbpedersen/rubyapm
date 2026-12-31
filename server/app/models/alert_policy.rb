class AlertPolicy < ApplicationRecord
  METRICS = {
    "apdex" => { label: "Apdex", unit: "apdex", default: ["below", 0.85] },
    "error_rate" => { label: "Error rate (%)", unit: "%", default: ["above", 5] },
    "p95" => { label: "p95 response time (ms)", unit: "ms", default: ["above", 2000] },
    "avg" => { label: "Average response time (ms)", unit: "ms", default: ["above", 1000] },
    "throughput" => { label: "Throughput (rpm)", unit: "rpm", default: ["below", 1] },
    "external_avg" => { label: "External API avg (ms)", unit: "ms", default: ["above", 1000] },
    "slow_queries" => { label: "Slow queries per minute", unit: "rpm", default: ["above", 10] },
    # Built in, one per app: only its name, webhook and on/off can be changed.
    "not_reporting" => { label: "Minutes without data", unit: "min", default: ["above", 5] }
  }.freeze

  belongs_to :app
  has_many :incidents, dependent: :delete_all

  validates :name, presence: true
  validates :metric, inclusion: { in: METRICS.keys }
  validates :comparison, inclusion: { in: %w[above below] }
  validates :tx_type, inclusion: { in: %w[web job] }
  validates :threshold, numericality: true
  validates :window_minutes, numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 60 }
  validates :min_samples, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :webhook_url_is_http
  validate :one_built_in_not_reporting_policy
  before_validation :fix_not_reporting_condition, if: :not_reporting?

  scope :enabled, -> { where(enabled: true) }

  def self.defaults_for(app)
    [
      { name: "Web Apdex low", metric: "apdex", comparison: "below", threshold: 0.85 },
      { name: "Web error rate high", metric: "error_rate", comparison: "above", threshold: 5 },
      { name: "Web p95 slow", metric: "p95", comparison: "above", threshold: 2000 },
      { name: "App not reporting", metric: "not_reporting" }
    ].map { |attrs| app.alert_policies.new(attrs) }
  end

  def open_incident
    incidents.find_by(closed_at: nil)
  end

  def breached?(value)
    return false if value.nil?
    comparison == "above" ? value > threshold : value < threshold
  end

  def not_reporting? = metric == "not_reporting"

  def unit = METRICS.dig(metric, :unit)
  def metric_label = METRICS.dig(metric, :label)

  def condition_text
    return "Not reporting: no data for #{window_minutes} min" if not_reporting?

    scope = tx_name.presence || (tx_type == "job" ? "all jobs" : "all web requests")
    scope = "#{target} (#{scope})" if metric == "external_avg" && target.present?
    "#{metric_label} #{comparison} #{format_value(threshold)} over #{window_minutes} min · #{scope}"
  end

  def format_value(v)
    return "–" if v.nil?
    case unit
    when "apdex" then format("%.2f", v)
    when "%" then "#{v.round(2)}%"
    when "ms" then Metrics.format_ms(v)
    when "min" then "#{v.round} min"
    else "#{v.round(2)} rpm"
    end
  end

  private

  def fix_not_reporting_condition
    self.comparison = "above"
    self.window_minutes = App::SILENT_AFTER.in_minutes.to_i
    self.threshold = window_minutes
    self.min_samples = 0
  end

  def one_built_in_not_reporting_policy
    if persisted? && metric_changed? && [metric, metric_was].include?("not_reporting")
      errors.add(:metric, "cannot be changed to or from “not reporting”")
    elsif new_record? && not_reporting? && AlertPolicy.exists?(app_id: app_id, metric: metric)
      errors.add(:metric, "“not reporting” already exists for this app")
    end
  end

  def webhook_url_is_http
    return if webhook_url.blank?
    uri = URI.parse(webhook_url)
    return errors.add(:webhook_url, "must be an http(s) URL") unless uri.is_a?(URI::HTTP) && uri.host.present?
    return if WebhookTarget.allow_private?
    errors.add(:webhook_url, "must use port 80 or 443") unless WebhookTarget::PORTS.include?(uri.port)
    literal = (IPAddr.new(uri.host.delete("[]")) rescue nil)
    errors.add(:webhook_url, "must point at a public internet address") if literal && WebhookTarget.blocked?(literal.to_s)
  rescue URI::InvalidURIError
    errors.add(:webhook_url, "is not a valid URL")
  end
end

# Checks every enabled policy against its last `window_minutes` of complete
# minutes, opens an incident when the condition is breached and closes it
# once the metric is back on the right side of the threshold. An app that has
# gone silent has not recovered: its incidents stay open, and its "not
# reporting" policy opens one.
class AlertEvaluator
  INGEST_LAG = Metrics::INGEST_LAG

  # Longest pause after the last payload at which the app still counts as reporting.
  REPORTING_GAP = 90.seconds

  def self.run(now: Time.current)
    alerts_since = Heartbeat.beat("alerts", now).since
    AlertPolicy.enabled.includes(:app).find_each { |policy| new(policy, now: now, alerts_since: alerts_since).evaluate }
  ensure
    # Again at the end, so a slow run is not mistaken for a stopped server.
    Heartbeat.where(name: "alerts").update_all(beat_at: Time.current)
  end

  attr_reader :policy, :value, :samples

  # +alerts_since+: since when alerts have been evaluated without a break.
  def initialize(policy, now: Time.current, alerts_since: nil)
    @policy = policy
    @now = now
    @alerts_since = alerts_since
  end

  def evaluate
    return evaluate_not_reporting if policy.not_reporting?

    @value, @samples = measure
    policy.update_columns(last_value: @value, last_evaluated_at: @now)
    incident = policy.open_incident
    measurable = @value && @samples >= policy.min_samples

    if measurable && policy.breached?(@value)
      if incident
        peak = worst(incident.peak_value, @value)
        incident.update!(last_value: @value, peak_value: peak)
      else
        open_incident
      end
    elsif incident && recovered?(measurable)
      close(incident)
    end
  end

  # Complete minutes only: [first, last] inclusive.
  def window
    last = Time.at(((@now.to_i - INGEST_LAG) / 60 - 1) * 60).utc
    [last - (policy.window_minutes - 1).minutes, last]
  end

  def measure
    first, last = window
    case policy.metric
    when "external_avg" then external_avg(first, last)
    when "slow_queries"
      slow = SqlRollup.where(app_id: policy.app_id, ts: first..last).then { |s| tx_filter(s, :tx_name) }.sum(:slow_count)
      [slow.to_f / policy.window_minutes, Float::INFINITY]
    else tx_metric(first, last)
    end
  end

  private

  # The value is the number of whole minutes since the last payload.
  def evaluate_not_reporting
    seen = policy.app.last_seen_at
    @value = seen && [((@now - seen) / 60).floor, 0].max
    policy.update_columns(last_value: @value, last_evaluated_at: @now)
    return unless seen # never reported

    incident = policy.open_incident
    if incident.nil?
      open_incident if silent_long_enough?(seen)
    elsif seen > incident.opened_at
      close(incident)
    else
      incident.update!(last_value: @value, peak_value: worst(incident.peak_value, @value))
    end
  end

  def silent_long_enough?(seen)
    alerts_since = @alerts_since || Heartbeat.find_by(name: "alerts")&.since
    since = alerts_since && Heartbeat.listening_since(alerts_since, @now)
    since.present? && @now - [seen, since].max >= App::SILENT_AFTER
  end

  # Whether a condition that is no longer breached means things are better,
  # rather than that the data stopped coming.
  def recovered?(measurable)
    case policy.metric
    when "throughput" then measurable # silence is 0 rpm
    when "slow_queries" then reporting_throughout_window? # a rate: missing minutes lower it
    else
      measurable ? reporting? : @samples.zero? && reporting_throughout_window?
    end
  end

  def reporting?
    seen = policy.app.last_seen_at
    seen.nil? || @now - seen <= [policy.window_minutes.minutes, REPORTING_GAP].min
  end

  def reporting_throughout_window?
    since = policy.app.reporting_since
    reporting? && (since.nil? || since <= window.first)
  end

  def close(incident)
    incident.update!(closed_at: @now, last_value: @value)
    Notifier.deliver(incident, :resolved)
  end

  def open_incident
    incident = policy.incidents.create!(app_id: policy.app_id, opened_at: @now, threshold: policy.threshold,
                                        opened_value: @value, peak_value: @value, last_value: @value)
    Notifier.deliver(incident, :opened)
  rescue ActiveRecord::RecordNotUnique
    nil # another evaluator opened it first
  end

  def worst(a, b)
    return b if a.nil?
    policy.comparison == "above" ? [a, b].max : [a, b].min
  end

  def tx_filter(scope, column)
    scope = scope.where(tx_type: policy.tx_type)
    policy.tx_name.present? ? scope.where(column => policy.tx_name) : scope
  end

  def tx_metric(first, last)
    scope = if policy.tx_name.present?
              TxRollup.where(app_id: policy.app_id, tx_type: policy.tx_type, name: policy.tx_name, ts: first..last)
            else
              AppRollup.where(app_id: policy.app_id, tx_type: policy.tx_type, ts: first..last)
            end
    rows = scope.pluck(:count, :total, :errors_count, :apdex_s, :apdex_t, :apdex_f, :max, :hist)
    count = rows.sum { |r| r[0].to_i }
    return [policy.metric == "throughput" ? 0.0 : nil, policy.metric == "throughput" ? Float::INFINITY : 0] if count.zero?

    value = case policy.metric
            when "throughput" then count.to_f / policy.window_minutes
            when "avg" then rows.sum { |r| r[1].to_f } / count
            when "error_rate" then rows.sum { |r| r[2].to_i } * 100.0 / count
            when "apdex"
              s = rows.sum { |r| r[3].to_i }
              t = rows.sum { |r| r[4].to_i }
              f = rows.sum { |r| r[5].to_i }
              (s + t / 2.0) / [s + t + f, 1].max
            when "p95"
              hist = rows.map { |r| Metrics.hist_array(r[7]) }.transpose.map(&:sum)
              [Metrics.percentile(hist, 0.95), rows.filter_map { |r| r[6] }.max].compact.min
            end
    [value, policy.metric == "throughput" ? Float::INFINITY : count]
  end

  def external_avg(first, last)
    scope = SegmentRollup.where(app_id: policy.app_id, category: "external", ts: first..last)
    scope = tx_filter(scope, :tx_name)
    scope = scope.where("name LIKE ?", "External/#{ActiveRecord::Base.sanitize_sql_like(policy.target)}/%") if policy.target.present?
    count, total = scope.pick(Arel.sql("sum(count), sum(total)"))
    count = count.to_i
    [count.positive? ? total.to_f / count : nil, count]
  end
end

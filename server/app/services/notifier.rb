require "net/http"

# Tells people about incident open/resolve events: posts to the policy's
# webhook, if it has one, and emails every user who wants alert emails, if the
# server has SMTP configured. The webhook payload's
# `text` field makes it work as a Slack (or Mattermost/Discord-compatible)
# incoming webhook; the other fields are for custom receivers.
class Notifier
  def self.base_url
    ENV.fetch("RUBY_APM_BASE_URL", "http://localhost:4400")
  end

  # Upper bound on one email, however slowly the SMTP server answers.
  EMAIL_DEADLINE = 10

  class EmailDeadlineExceeded < StandardError; end

  # +errors+ is [[fingerprint, count], ...] for an opened error_count or
  # error_rate incident.
  def self.deliver(incident, event, errors: [])
    new(incident, event, errors: errors).deliver
  end

  # Posts a test message to the policy's webhook, through the same guard and
  # timeouts as a real notification. Records nothing. Returns nil, or what to
  # show about the failure.
  def self.deliver_test(policy)
    post_webhook(policy.webhook_url, {
      text: "🧪 Test notification from RubyAPM: #{policy.app.name} · #{policy.name}. This is only a test; there is no incident.",
      event: "test", app: policy.app.name, policy: policy.name
    })
  end

  # Returns nil, or what to show about the failure.
  def self.post_webhook(url, body)
    uri = URI.parse(url)
    address = WebhookTarget.resolve!(uri)
    http = Net::HTTP.new(uri.host, uri.port)
    http.ipaddr = address if address # connect to the vetted address; TLS still checks the host name
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = 3
    http.read_timeout = 5
    response = http.post(uri.request_uri, body.to_json, "Content-Type" => "application/json", "User-Agent" => "RubyAPM")
    "HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
  rescue WebhookTarget::Blocked => e
    "not sent: #{e.message}"
  rescue StandardError
    # Details (connection refused vs timeout) would map out other hosts.
    "delivery failed"
  end

  def initialize(incident, event, errors: [])
    @errors = errors
    @incident = incident
    @event = event
    @policy = incident.alert_policy
  end

  def payload
    app = @incident.app
    value = @event == :opened ? @incident.opened_value : @incident.last_value
    verb = @event == :opened ? "🔴 Opened" : "✅ Resolved"
    listed = error_details
    {
      text: "#{verb}: #{app.name} · #{@policy.name} — #{summary(value, listed)} #{url}",
      event: @event.to_s, app: app.name, policy: @policy.name, metric: @policy.metric,
      value: value, threshold: @incident.threshold, comparison: @policy.comparison,
      transaction: @policy.tx_name, opened_at: @incident.opened_at.iso8601, closed_at: @incident.closed_at&.iso8601, url: url,
      **(lists_errors?(listed) ? { errors: listed } : {})
    }
  end

  def url
    link(:app_alerts_url, incident: @incident.id)
  end

  # Records the outcome of this event on the incident: what failed in
  # notify_error, what got through in notified_via. Leaves both alone when
  # there was nobody to tell.
  def deliver
    errors = {} # channel => nil on success
    errors["webhook"] = deliver_webhook if @policy.webhook_url.present?
    if SmtpSettings.configured?
      recipients = User.alert_recipients.order(:id).pluck(:email)
      errors["email"] = deliver_email(recipients) if recipients.any?
    end
    return if errors.empty?

    @incident.update_columns(notify_error: errors.values.compact.join("; ").presence,
                             notified_via: errors.filter_map { |channel, error| channel unless error }.join(", ").presence)
  end

  private

  # An error_rate notification with nothing to list is sent without the key.
  # (Only an opened one is ever given errors.)
  def lists_errors?(listed)
    @policy.error_count? || listed.any?
  end

  def summary(value, listed)
    threshold = @policy.format_value(@incident.threshold)
    window = "#{@policy.window_minutes} min"
    unless @policy.error_count?
      sentence = "#{@policy.metric_label} is #{@policy.format_value(value)} (threshold #{@policy.comparison} #{threshold})."
      return sentence if listed.empty?

      # format_value would show a count as a percentage here.
      return "#{sentence}\nTop errors in #{window}:\n#{error_lines(listed, window) { |count| count }}\nAlert:"
    end

    return "no error has occurred more than #{threshold} in #{window} for a full window." if @event == :resolved

    "more than #{threshold} in #{window}:\n#{error_lines(listed, window) { |count| @policy.format_value(count) }}\nAlert:"
  end

  # One line per listed error; the block formats its count.
  def error_lines(listed, window)
    listed.map { |e| "#{e[:error_class]}: #{e[:message]} — #{yield e[:count]} in #{window} #{e[:url]}" }.join("\n")
  end

  def error_details
    groups = ErrorGroup.where(app_id: @incident.app_id, fingerprint: @errors.map(&:first)).index_by(&:fingerprint)
    @errors.filter_map do |fingerprint, count|
      next unless (group = groups[fingerprint])

      # Angle brackets are markup to Slack: a message must not ping a channel.
      message = group.message.to_s.squish.truncate(120).tr("<>", "‹›")
      { error_class: group.error_class.tr("<>", "‹›"), message: message, count: count.to_i,
        url: link(:app_error_url, fingerprint) }
    end
  end

  # A dashboard URL under RUBY_APM_BASE_URL, which may carry a path prefix.
  def link(helper, *args, **params)
    base = URI(self.class.base_url)
    Rails.application.routes.url_helpers.public_send(
      helper, @incident.app, *args, **params, protocol: base.scheme, host: base.host,
      port: (base.port unless base.port == base.default_port), script_name: base.path.chomp("/")
    )
  end

  def deliver_webhook
    self.class.post_webhook(@policy.webhook_url, payload)
  rescue StandardError
    "delivery failed"
  end

  # One message per user, so nobody sees anyone else's address. A server that
  # refuses one message still gets the others. Any other failure (down,
  # hanging, bad credentials) ends the attempt: repeating it for every user
  # would hold up the remaining policies. The details only go to the log.
  def deliver_email(recipients)
    data = payload
    failed = false
    recipients.each do |recipient|
      Timeout.timeout(EMAIL_DEADLINE, EmailDeadlineExceeded) do
        AlertMailer.incident(recipient, data).deliver_now
      end
    rescue Net::SMTPFatalError, Net::SMTPServerBusy, Net::SMTPSyntaxError => e
      failed = true
      log_email_failure(e)
    end
    "email delivery failed" if failed
  rescue StandardError => e
    log_email_failure(e)
    "email delivery failed"
  end

  def log_email_failure(error)
    Rails.logger.warn("[alert email] incident #{@incident.id}: #{error.class}: #{error.message}")
  end
end

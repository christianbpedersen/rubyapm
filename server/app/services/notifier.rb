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

  def self.deliver(incident, event)
    new(incident, event).deliver
  end

  def initialize(incident, event)
    @incident = incident
    @event = event
    @policy = incident.alert_policy
  end

  def payload
    app = @incident.app
    value = @event == :opened ? @incident.opened_value : @incident.last_value
    verb = @event == :opened ? "🔴 Opened" : "✅ Resolved"
    {
      text: "#{verb}: #{app.name} · #{@policy.name} — #{summary(value)}. #{url}",
      event: @event.to_s, app: app.name, policy: @policy.name, metric: @policy.metric,
      value: value, threshold: @incident.threshold, comparison: @policy.comparison,
      transaction: @policy.tx_name, opened_at: @incident.opened_at.iso8601, closed_at: @incident.closed_at&.iso8601, url: url
    }
  end

  # RUBY_APM_BASE_URL may carry a path prefix (https://host/apm).
  def url
    base = URI(self.class.base_url)
    Rails.application.routes.url_helpers.app_alerts_url(
      @incident.app, incident: @incident.id, protocol: base.scheme, host: base.host,
      port: (base.port unless base.port == base.default_port), script_name: base.path.chomp("/")
    )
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

  def summary(value)
    unless @policy.not_reporting?
      return "#{@policy.metric_label} is #{@policy.format_value(value)} " \
             "(threshold #{@policy.comparison} #{@policy.format_value(@incident.threshold)})"
    end
    return "the app is reporting again" if @event == :resolved

    "the app is not reporting: no data for #{@policy.format_value(value)}"
  end

  # Returns nil, or what to show about the failure.
  def deliver_webhook
    uri = URI.parse(@policy.webhook_url)
    address = WebhookTarget.resolve!(uri)
    http = Net::HTTP.new(uri.host, uri.port)
    http.ipaddr = address if address # connect to the vetted address; TLS still checks the host name
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = 3
    http.read_timeout = 5
    response = http.post(uri.request_uri, payload.to_json, "Content-Type" => "application/json", "User-Agent" => "RubyAPM")
    "HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
  rescue WebhookTarget::Blocked => e
    "not sent: #{e.message}"
  rescue StandardError
    # Details (connection refused vs timeout) would map out other hosts.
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

require_relative "email_support"

class AlertEmailDeliveryTest < EmailAcceptance::TestCase
  EVERYONE = %w[ada@example.com bo@example.com cy@example.com].freeze

  setup do
    user("ada@example.com", role: "admin")
    user("bo@example.com")
    User.create!(email: "cy@example.com", role: "member") # invited, no password yet: still a user
    @app = quiet_app("Storefront Zeta")
    @smtp = smtp
    @env = smtp_env(@smtp.port)
  end

  # Every user got exactly one email, and nobody else got any.
  def assert_each_user_emailed_once(messages)
    assert_equal EVERYONE, messages.flat_map(&:recipients).sort, "one email per user"
  end

  def assert_email_describes(message, policy:, value:, url:)
    text = readable(message)
    assert_includes text, url
    prose = text.gsub(%r{https?://[^\s"<>]+}, "")
    assert_includes prose, "Storefront Zeta"
    assert_includes prose, policy
    assert_match value, prose, "value"
    assert_match(/(?<![\d.])7\.5/, prose, "threshold")
  end

  test "opening and resolving an incident without a webhook emails every user once each" do
    policy = error_policy(@app, "Checkout errors")
    breaking(@app)
    evaluate_alerts(@env)

    incident = policy.reload.open_incident
    assert incident, "incident opened"
    opened = @smtp.messages.dup
    assert_each_user_emailed_once(opened)
    opened.each { |m| assert_email_describes(m, policy: "Checkout errors", value: /(?<![\d.])25(\.0+)?%/, url: incident_url(incident)) }
    assert_nil incident.notify_error

    evaluate_alerts(@env) # still breaching: nothing new
    assert_equal opened.size, @smtp.messages.size, "no repeat email while the incident stays open"

    @smtp.messages.clear
    recovered(@app)
    evaluate_alerts(@env)

    assert_not incident.reload.open?, "incident resolved"
    assert_each_user_emailed_once(@smtp.messages)
    @smtp.messages.each { |m| assert_email_describes(m, policy: "Checkout errors", value: /(?<![\d.])2\.5%/, url: incident_url(incident)) }
    assert_nil incident.notify_error
  end

  test "a policy with a webhook posts it unchanged and emails the same link" do
    hook = webhook
    policy = error_policy(@app, "Payment errors", webhook_url: hook.url)
    breaking(@app)
    evaluate_alerts(@env)
    incident = policy.reload.open_incident

    assert_equal 1, hook.bodies.size
    body = hook.bodies.first
    assert_equal %w[app closed_at comparison event metric opened_at policy text threshold transaction url value], body.keys.sort
    assert_equal [ "opened", "Storefront Zeta", "Payment errors", 25.0, 7.5 ], body.values_at("event", "app", "policy", "value", "threshold")
    assert_equal incident_url(incident), body["url"]
    assert_each_user_emailed_once(@smtp.messages)
    @smtp.messages.each { |m| assert_includes readable(m), body["url"] }
    assert_nil incident.notify_error

    @smtp.messages.clear
    recovered(@app)
    evaluate_alerts(@env)

    assert_equal %w[opened resolved], hook.bodies.map { |b| b["event"] }
    assert_each_user_emailed_once(@smtp.messages)
    assert_nil incident.reload.notify_error
  end

  test "a failing webhook is still recorded and does not stop the email" do
    hook = webhook("500 Internal Server Error")
    policy = error_policy(@app, "Payment errors", webhook_url: hook.url)
    breaking(@app)
    evaluate_alerts(@env)

    assert_each_user_emailed_once(@smtp.messages)
    assert_includes policy.reload.open_incident.notify_error.to_s, "HTTP 500"
  end
end

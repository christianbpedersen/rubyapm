require_relative "email_support"

class AlertEmailFailureTest < EmailAcceptance::TestCase
  setup do
    user("ada@example.com", role: "admin")
    @app = quiet_app("Flaky Mail")
  end

  def two_breaching_policies(**options)
    policies = [ error_policy(@app, "First errors", **options), error_policy(@app, "Second errors", threshold: 10, **options) ]
    breaking(@app)
    policies
  end

  # Both policies were evaluated, and each incident carries a note that gives
  # nothing away about the SMTP server.
  def assert_recorded_on_every_incident(policies, port)
    policies.each do |policy|
      assert policy.reload.last_evaluated_at, "#{policy.name} evaluated"
      incident = policy.open_incident
      assert incident, "#{policy.name} opened an incident"
      note = incident.notify_error
      assert note.present?, "#{policy.name}: email failure recorded in notify_error"
      [ EmailAcceptance::FakeSmtp::SECRET, "relay denied", "5.1.1", "127.0.0.1", port.to_s,
        "ECONNREFUSED", "Connection refused", "Net::", "Errno" ].each do |raw|
        assert_not_includes note, raw, "no raw SMTP error in notify_error"
      end
    end
  end

  test "an SMTP server that refuses the mail is recorded and every policy is still evaluated" do
    server = smtp(:reject)
    policies = two_breaching_policies
    evaluate_alerts(smtp_env(server.port))

    assert_operator server.connections, :>=, 1, "tried to send"
    assert_recorded_on_every_incident(policies, server.port)
  end

  test "an unreachable SMTP server is recorded and every policy is still evaluated" do
    port = free_port # nothing listens here
    policies = two_breaching_policies
    evaluate_alerts(smtp_env(port))

    assert_recorded_on_every_incident(policies, port)
  end

  { hang: "never answers", stall: "never confirms the message" }.each do |mode, what|
    test "a send to an SMTP server that #{what} gives up within 10 seconds" do
      server = smtp(mode)
      policies = two_breaching_policies
      elapsed = evaluate_alerts(smtp_env(server.port))
      sleep 0.5 # let the fake server notice the last hang-up

      assert server.durations.any?, "tried to send"
      assert_operator server.durations.max, :<=, 11.5, "each send gives up within 10 s (held #{server.durations.map { |d| d.round(1) }} s)"
      assert_operator elapsed, :<, 35, "two incidents, one user: at most two sends plus boot"
      assert_recorded_on_every_incident(policies, server.port)
    end
  end

  test "an email failure is recorded even when the webhook succeeds, and on resolve too" do
    hook = webhook
    server = smtp(:reject)
    policy = error_policy(@app, "Hooked errors", webhook_url: hook.url)
    breaking(@app)
    evaluate_alerts(smtp_env(server.port))

    incident = policy.reload.open_incident
    assert_equal 1, hook.bodies.size
    assert incident.notify_error.present?, "webhook success must not hide the email failure"

    incident.update_columns(notify_error: nil)
    recovered(@app)
    evaluate_alerts(smtp_env(server.port))

    assert_not incident.reload.open?
    assert_equal 2, hook.bodies.size
    assert incident.notify_error.present?, "failure to send the resolve email recorded"
  end
end

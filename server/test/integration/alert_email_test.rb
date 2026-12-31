require "test_helper"

class AlertEmailTest < ActionDispatch::IntegrationTest
  setup do
    @env = ENV.to_h.select { |k, _| k.start_with?("RUBY_APM_SMTP_") }
    @env.each_key { |k| ENV.delete(k) }
    ActionMailer::Base.deliveries.clear
    @app = App.create!(name: "Shop", api_key: "nf_#{SecureRandom.hex(8)}")
    @policy = @app.alert_policies.first
    @incident = @policy.incidents.create!(app: @app, opened_at: Time.current, threshold: 5, opened_value: 9, last_value: 9)
  end

  teardown do
    ENV.keys.grep(/\ARUBY_APM_SMTP_/).each { |k| ENV.delete(k) }
    ENV.update(@env)
  end

  test "records the channel only when someone was actually told" do
    user = User.create!(email: "a@example.com", role: "admin")
    Notifier.deliver(@incident, :opened)
    assert_nil @incident.reload.notified_via, "no SMTP"

    ENV["RUBY_APM_SMTP_ADDRESS"] = "smtp.example.com"
    user.update!(alert_emails: false)
    Notifier.deliver(@incident, :opened)
    assert_nil @incident.reload.notified_via, "everyone opted out"
    assert_empty ActionMailer::Base.deliveries

    user.update!(alert_emails: true)
    Notifier.deliver(@incident, :opened)
    assert_equal "email", @incident.reload.notified_via
    assert_equal [ [ "a@example.com" ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  test "a password is only sent over TLS unless told otherwise" do
    ENV["RUBY_APM_SMTP_ADDRESS"] = "smtp.example.com"
    assert_equal [ 587, false, nil, true ], SmtpSettings.to_h.values_at(:port, :tls, :enable_starttls, :enable_starttls_auto)

    ENV["RUBY_APM_SMTP_USERNAME"] = "apikey"
    assert_equal [ false, :always, false, :plain ], SmtpSettings.to_h.values_at(:tls, :enable_starttls, :enable_starttls_auto, :authentication)

    ENV["RUBY_APM_SMTP_PORT"] = "465"
    assert_equal [ true, nil, false ], SmtpSettings.to_h.values_at(:tls, :enable_starttls, :enable_starttls_auto)
  end
end

require_relative "email_support"

class AlertEmailSettingsTest < EmailAcceptance::TestCase
  NOBODY_NOTIFIED = /\b(no[ -]?one|nobody)\s+(is|gets|will\s+be)\s+(notified|emailed|told)/i

  def page_text(page) = page.text.squish

  test "without SMTP nothing is sent and the alerts page says no one is notified" do
    admin = user("ada@example.com", role: "admin")
    app = quiet_app("Silent")
    policy = error_policy(app, "Silent errors")
    server = smtp
    env = { "RUBY_APM_SMTP_PORT" => server.port.to_s } # no address: not configured
    breaking(app)
    evaluate_alerts(env)

    incident = policy.reload.open_incident
    assert incident
    assert_equal 0, server.connections, "nothing sent"
    assert_nil incident.notify_error, "not sending is not a failure"

    assert_match NOBODY_NOTIFIED, page_text(browse(admin, env).get("/apps/#{app.id}/alerts"))
  end

  test "with SMTP the alerts page no longer presents a policy without a webhook as silent" do
    admin = user("ada@example.com", role: "admin")
    app = quiet_app("Loud")
    error_policy(app, "Loud errors")
    text = page_text(browse(admin, smtp_env(smtp.port)).get("/apps/#{app.id}/alerts"))

    assert_no_match NOBODY_NOTIFIED, text
    assert_no_match(/dashboard only/i, text)
  end

  # The Account page control: a checkbox about alert emails, or buttons that
  # turn them off and on. Field and route names are the implementer's choice.
  def set_alert_emails(browser, on)
    page = browser.get("/account")
    box = page.css("form input[type=checkbox]").find { |b| context_of(page, b).match?(/alert|incident/i) }
    if box
      browser.submit(box.ancestors("form").first, checked: { box => on })
      page = browser.get("/account")
      box = page.css("form input[type=checkbox]").find { |b| context_of(page, b).match?(/alert|incident/i) }
      assert_equal on, !box["checked"].nil?, "Account page remembers the choice"
      return
    end

    wanted = on ? /\b(on|enable|resume|subscribe|start|unmute)\b|send me|email me/i : /\b(off|disable|stop|unsubscribe|pause|mute)\b|don.t (send|email)/i
    page.css("form").each do |form|
      next unless context_of(page, form).then { |c| c.match?(/alert|incident/i) && c.match?(/mail/i) }

      button = form.css("input[type=submit], button").find { |b| "#{b['value'] if b.name == 'input'} #{b.text}".match?(wanted) }
      return browser.submit(form, button: button) if button
    end
    flunk "no control on the Account page to turn alert emails #{on ? 'on' : 'off'}"
  end

  # What a reader sees around a control: its label, its form and its panel.
  def context_of(page, node)
    label = node["id"] && page.at_css("label[for='#{node['id']}']")
    form = node.name == "form" ? node : node.ancestors("form").first
    panel = node.ancestors.find { |a| a.element? && a["class"].to_s.split.include?("panel") }
    [ node["name"], node["id"], label&.text, node.ancestors("label").first&.text, form&.text, panel&.text ].join(" ").squish
  end

  test "a user can turn their alert emails off and on again from the Account page" do
    user("ada@example.com", role: "admin")
    bo = user("bo@example.com") # not an admin
    app = quiet_app("Opt Out")
    error_policy(app, "Opt out errors")
    server = smtp
    env = smtp_env(server.port)
    browser = browse(bo, env)

    set_alert_emails(browser, false)
    breaking(app)
    evaluate_alerts(env)
    assert_equal %w[ada@example.com], server.messages.flat_map(&:recipients), "bo turned emails off; ada did not"

    server.messages.clear
    set_alert_emails(browser, true)
    recovered(app)
    evaluate_alerts(env)
    assert_equal %w[ada@example.com bo@example.com], server.messages.flat_map(&:recipients).sort
  end

  test "the server README documents the SMTP settings" do
    readme = Rails.root.join("README.md").read
    assert_match(/SMTP/, readme)
    %w[RUBY_APM_SMTP_ADDRESS RUBY_APM_SMTP_PORT RUBY_APM_SMTP_FROM].each { |name| assert_includes readme, name }
  end
end

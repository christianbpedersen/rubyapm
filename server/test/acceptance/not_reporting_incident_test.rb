require_relative "not_reporting_support"

class NotReportingIncidentTest < NotReportingTestCase
  test "one incident after 5 minutes without a payload, closed when a payload arrives" do
    app = new_app("Vanishing Shop")
    minutes 7, app => :healthy
    assert_no_not_reporting app, "none while the app reports"

    minutes 4
    assert_no_not_reporting app, "none before 5 minutes of silence"

    minutes 3
    incident = assert_one_open_not_reporting(app)

    minutes 30
    assert_equal incident["id"], assert_one_open_not_reporting(app, "still one after a long outage")["id"]

    # An idle payload, with no requests in it, is enough.
    minutes 1, app => :idle
    closed = not_reporting_incidents(app)
    assert_equal [ incident["id"] ], closed.map { |i| i["id"] }
    assert_not closed.first["open"], "closed by the payload"
    assert closed.first["closed_at"]
  end

  test "is shown with the other incidents and listed by REST and MCP" do
    app = new_app("Shown Shop")
    minutes 6, app => :healthy
    minutes 10

    incident = assert_one_open_not_reporting(app)
    assert_equal [ incident["id"] ], not_reporting(mcp_incidents(app)).map { |i| i["id"] }, "MCP incident list"

    assert text_of(overview(app).css(".callout.bad")).grep(NOT_REPORTING).any?, "overview shows the open incident"
    alerts = alerts_page(app)
    assert text_of(alerts.css(".callout.bad")).grep(NOT_REPORTING).any?, "alerts page shows the open incident"
    history = alerts.css(".panel").find { |p| p.at_css("h2")&.text == "Incident history" }
    assert text_of(history.css("tbody tr")).grep(NOT_REPORTING).any?, "incident history lists it"
  end

  # The ticket does not say where the webhook is set, so this accepts any
  # dashboard form about "not reporting" with a webhook field: on the alerts
  # page, the app's settings page, or behind an Edit link of a "not reporting"
  # row. It is filled in and submitted as a browser would.
  def set_not_reporting_webhook(app, url)
    sign_in
    alerts = "/apps/#{app.id}/alerts"
    linked = page(alerts).css("tr, li, .panel")
                         .select { |n| n.text.match?(NOT_REPORTING) }
                         .sort_by { |n| n.text.length }
                         .flat_map { |n| n.css("a[href]").map { |a| a["href"] }.grep(%r{/alerts/\d+/edit}).first(1) }
    candidates = linked.first(1).map { |path| [ path, true ] } + [ alerts, "/apps/#{app.id}/settings" ].map { |p| [ p, false ] }

    candidates.each do |path, about_not_reporting|
      doc = page(path)
      doc.css("form").each do |form|
        field = form.css("input").find { |i| i["name"].to_s.match?(/webhook/i) }
        next unless field

        context = form.ancestors.find { |a| a["class"].to_s.split.include?("panel") } || form
        next unless about_not_reporting || context.text.match?(NOT_REPORTING)

        return submit_form(form, path, field["name"] => url)
      end
    end
    flunk "no dashboard form to set the webhook of the \"not reporting\" incident"
  end

  def submit_form(form, path, values)
    fields = []
    form.css("input, select, textarea").each do |el|
      name = el["name"]
      type = el["type"].to_s.downcase
      next if name.nil? || el["disabled"] || %w[submit button image reset file].include?(type)
      next if %w[checkbox radio].include?(type) && el["checked"].nil?

      value = case el.name
      when "select" then (o = el.at_css("option[selected]") || el.at_css("option")) && (o["value"] || o.text)
      when "textarea" then el.text
      else el["value"].to_s
      end
      fields << [ name, value ]
    end
    fields.reject! { |name, _| values.key?(name) }
    fields.concat(values.to_a)
    # "_method" (PATCH) rides along in the body and Rails honours it.
    post form["action"].presence || path, params: URI.encode_www_form(fields),
                                          headers: { "Content-Type" => "application/x-www-form-urlencoded" }
    assert_includes 200..399, response.status, "saving the webhook failed"
  end

  test "sends the open and the resolve notification once each to the webhook the user sets" do
    app = new_app("Paging Shop")
    hook = webhook
    minutes 6, app => :healthy
    set_not_reporting_webhook(app, hook.url)
    assert_empty hook.bodies

    minutes 20
    assert_equal %w[opened], hook.bodies.map { |b| b["event"] }, "one open notification"
    opened = hook.bodies.first
    assert_equal "Paging Shop", opened["app"]
    assert_match(/report/i, opened["text"])

    minutes 5, app => :idle
    assert_equal %w[opened resolved], hook.bodies.map { |b| b["event"] }, "one resolve notification"
    assert_match(/report/i, hook.bodies.last["text"])
  end

  # Flushes the real agent in a process with no traffic and delivers whatever it
  # would have posted.
  def flush_idle_agent(app)
    bodies = []
    RubyAPM.reporter.define_singleton_method(:post) { |b| bodies << b; true }
    RubyAPM.reporter.flush
    bodies.each do |body|
      post "/api/v1/ingest", params: body, headers: { "Content-Type" => "application/msgpack", "Content-Encoding" => "gzip",
                                                      "Authorization" => "Bearer #{app.api_key}" }
      assert_response :accepted
    end
    bodies.size
  end

  test "a quiet app that still sends payloads resolves as before and is not reported as down" do
    quiet = new_app("Quiet Night")
    down = new_app("Down Control")
    minutes 7, quiet => :errors, down => :errors
    errors = quiet.alert_policies.find_by!(name: "Web error rate high")
    assert errors.open_incident, "precondition: open"

    RubyAPM.reset!
    flush_idle_agent(quiet) # the first sample only sets the agent's baseline
    sent = 0
    15.times do
      travel 1.minute
      sent += flush_idle_agent(quiet)
      evaluate_alerts
    end
    assert_equal 15, sent, "an idle agent posts on every flush"

    assert_nil errors.reload.open_incident, "quiet night resolves the incident"
    assert_empty quiet.incidents.open.reload, "nothing left open"
    assert_no_not_reporting quiet
    assert_one_open_not_reporting down
  ensure
    RubyAPM.reset!
  end

  test "an app that never reported gets no incident" do
    never = new_app("Never Installed")
    down = new_app("Once Alive")
    minutes 6, down => :healthy
    minutes 15

    assert_one_open_not_reporting down
    assert_no_not_reporting never
    assert_empty never.incidents.reload
  end

  test "pages of a silent app say when data last arrived and show no policy as ok" do
    app = new_app("Silent Pages")
    minutes 6, app => :healthy
    ok = ->(doc) { text_of(doc.css(".badge")).grep(/\Aok\z/i) }
    assert ok.(alerts_page(app)).any?, "precondition: a reporting app's policies are ok"

    minutes 30

    { "overview" => overview(app), "alerts page" => alerts_page(app) }.each do |name, doc|
      content = doc.at_css(".content").text.squish
      assert_match(/\b30 ?(minutes?|mins?|m) ago\b/, content, "#{name} says how long ago data last arrived")
      assert_empty ok.(doc), "#{name}: no policy shows ok"
    end
  end
end

require "test_helper"

# The Applications page shows which apps have an open incident.
#
# Incidents are rows in the database (one test also opens one the whole way,
# through ingest and the alert evaluator); everything is read from the pages.
class AppsPageIncidentsTest < ActionDispatch::IntegrationTest
  setup do
    # Frozen: drill-down links of open incidents end at "now".
    travel_to Time.at(Time.now.to_i / 60 * 60 + 30).utc
    sign_in(email: "oncall@example.com", role: "member")
  end

  test "an incident opened by the alert evaluator shows on the app's card and links to the error" do
    app = quiet_app("Storefront")
    policy = app.alert_policies.create!(name: "Error spike", metric: "error_count", comparison: "above",
                                        threshold: 3, window_minutes: 5)
    decline_checkouts(app, 5)
    AlertEvaluator.run(now: Time.current)
    assert policy.reload.open_incident, "precondition: the incident opened"

    expected = investigate_path(app, "Error spike")
    assert_includes expected, "/errors/", "precondition: investigate goes to the error"

    get "/apps"
    assert_response :success
    assert_incident_shown app, "Error spike", expected
  end

  test "a card shows every open incident of its app" do
    app = quiet_app("Storefront")
    open_incident(app, "Error spike", metric: "error_rate", threshold: 5)
    open_incident(app, "Web Apdex low", metric: "apdex", comparison: "below", threshold: 0.85)
    open_incident(app, "Checkout slow", metric: "p95", threshold: 1000, tx_name: "OrdersController#create")
    names = [ "Error spike", "Web Apdex low", "Checkout slow" ]
    expected = names.to_h { |name| [ name, investigate_path(app, name) ] }

    get "/apps"
    assert_response :success
    expected.each { |name, path| assert_incident_shown app, name, path }
  end

  test "each name links where investigate does, whatever the policy watches" do
    app = quiet_app("Storefront")
    open_incident(app, "Checkout slow", metric: "p95", threshold: 1000, tx_name: "OrdersController#create")
    open_incident(app, "Payments slow", metric: "external_avg", threshold: 800, target: "payments.localhost")
    open_incident(app, "Database crawling", metric: "slow_queries", threshold: 10)
    open_incident(app, "Jobs failing", metric: "error_rate", threshold: 5, tx_type: "job")
    names = [ "Checkout slow", "Payments slow", "Database crawling", "Jobs failing" ]
    expected = names.to_h { |name| [ name, investigate_path(app, name) ] }
    assert_equal names.size, expected.values.uniq.size, "precondition: four different destinations"

    get "/apps"
    assert_response :success
    expected.each { |name, path| assert_incident_shown app, name, path }
  end

  test "apps with no incident or only closed ones show no marker" do
    troubled = quiet_app("Storefront")
    open_incident(troubled, "Error spike", metric: "error_rate", threshold: 5)

    never = quiet_app("Backoffice")
    never.alert_policies.create!(name: "Never fired", metric: "error_rate", comparison: "above", threshold: 5)

    recovered = quiet_app("Warehouse")
    open_incident(recovered, "Queue stuck", metric: "p95", threshold: 1000, closed_at: 10.minutes.ago)
    open_incident(recovered, "Disk slow", metric: "avg", threshold: 1000, closed_at: 1.minute.ago)

    get "/apps"
    assert_response :success
    assert_incident_shown troubled, "Error spike"
    assert_no_incident_marker never
    assert_no_incident_marker recovered
  end

  test "a closed incident is left off a card that has an open one" do
    app = quiet_app("Storefront")
    open_incident(app, "Error spike", metric: "error_rate", threshold: 5)
    open_incident(app, "Old slowness", metric: "p95", threshold: 1000, closed_at: 1.hour.ago)

    get "/apps"
    assert_response :success
    assert_incident_shown app, "Error spike"
    assert_not_includes card(app).text, "Old slowness"
  end

  test "one app's incident never appears on another app's card" do
    # Both apps have a policy of the same name, as the default policies do.
    first = quiet_app("Storefront")
    second = quiet_app("Backoffice")
    open_incident(first, "Web Apdex low", metric: "apdex", comparison: "below", threshold: 0.85)
    open_incident(first, "Checkout slow", metric: "p95", threshold: 1000)
    open_incident(second, "Web Apdex low", metric: "apdex", comparison: "below", threshold: 0.85)
    open_incident(second, "Nightly jobs failing", metric: "error_rate", threshold: 5, tx_type: "job")
    first_apdex = investigate_path(first, "Web Apdex low")
    second_apdex = investigate_path(second, "Web Apdex low")

    get "/apps"
    assert_response :success
    assert_incident_shown first, "Web Apdex low", first_apdex
    assert_incident_shown first, "Checkout slow"
    assert_incident_shown second, "Web Apdex low", second_apdex
    assert_incident_shown second, "Nightly jobs failing"
    assert_not_includes card(first).text, "Nightly jobs failing"
    assert_not_includes card(second).text, "Checkout slow"
    assert_empty card(first).css("a[href^='/apps/#{second.to_param}']"), "a link to the other app"
    assert_empty card(second).css("a[href^='/apps/#{first.to_param}']"), "a link to the other app"
  end

  test "the Applications page auto-refreshes with the same Live control as app pages" do
    app = quiet_app("Storefront")

    get "/apps/#{app.to_param}"
    assert_response :success
    app_page = autorefresh_setup

    get "/apps"
    assert_response :success
    assert_equal app_page, autorefresh_setup
  end

  private

  def quiet_app(name)
    App.create!(name: name, api_key: "nf_#{name.downcase}").tap { |a| a.alert_policies.destroy_all }
  end

  def open_incident(app, name, metric:, threshold:, comparison: "above", tx_type: "web", tx_name: nil,
                    target: nil, closed_at: nil)
    policy = app.alert_policies.create!(name: name, metric: metric, comparison: comparison, threshold: threshold,
                                        tx_type: tx_type, tx_name: tx_name, target: target)
    Incident.create!(app: app, alert_policy: policy, opened_at: 20.minutes.ago, closed_at: closed_at,
                     threshold: threshold, opened_value: threshold, peak_value: threshold, last_value: threshold)
  end

  def decline_checkouts(app, count)
    ts = Time.current.to_i / 60 * 60 - 120
    error = { "tx_type" => "web", "tx" => "CheckoutsController#create", "class" => "CardDeclined",
              "message" => "card declined", "backtrace" => [ "app/models/payment.rb:3" ], "count" => count,
              "last_at" => ts.to_f }
    bucket = { "id" => SecureRandom.uuid, "ts" => ts, "transactions" => [], "sql" => [], "errors" => [ error ] }
    post "/api/v1/ingest", params: { "v" => 1, "app" => app.name, "buckets" => [ bucket ] }.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
  end

  # Where "investigate →" for this policy goes on the app's overview.
  def investigate_path(app, policy_name)
    get "/apps/#{app.to_param}"
    assert_response :success
    callout = css_select(".callout").find { |c| c.at_css("strong")&.text == policy_name }
    assert callout, "no overview callout for #{policy_name}"
    callout.css("a").find { |a| a.text.include?("investigate") }["href"]
  end

  # The card on the Applications page whose heading links to the app.
  def card(app)
    heading = css_select(".panel h2 a[href='/apps/#{app.to_param}']").first
    assert heading, "no card for #{app.name}"
    heading.ancestors.find { |node| node["class"].to_s.split.include?("panel") }
  end

  def assert_incident_shown(app, policy_name, path = nil)
    panel = card(app)
    link = panel.css("a").find { |a| a.text.include?(policy_name) }
    assert link, "#{app.name}'s card has no link naming the open incident #{policy_name.inspect}"
    assert_equal path, link["href"], "#{policy_name} on #{app.name}'s card" if path

    marked = [ link, *link.css("*"), *link.ancestors.take_while { |node| node != panel } ]
    assert marked.any? { |node| alert_mark?(node) || alert_wording?(node) },
           "#{policy_name} on #{app.name}'s card is not marked as an alert"
  end

  def assert_no_incident_marker(app)
    panel = card(app)
    app.alert_policies.each { |policy| assert_not_includes panel.text, policy.name }
    marks = panel.css("*").select { |node| alert_mark?(node) }
    assert_empty marks.map(&:to_html), "#{app.name} has no open incident but its card has an alert marker"
  end

  # Styled or announced as an alert, the way the app's callouts and badges are.
  def alert_mark?(node)
    node["role"] == "alert" || node["class"].to_s.match?(/(?<![a-z])(bad|alert|danger|incidents?)(?![a-z])/i)
  end

  # Or says so, in its text or its accessible name.
  def alert_wording?(node)
    [ node.text, node["title"], node["aria-label"] ].join(" ").match?(/\b(alert|incident)/i)
  end

  # The auto-refresh wiring of the page just fetched.
  def autorefresh_setup
    body = css_select("body[data-controller~=autorefresh]").first
    assert body, "#{path} does not auto-refresh"
    button = css_select("button[data-autorefresh-target=indicator]").first
    assert button, "#{path} has no Live/Paused control"
    label = button.at_css("[data-autorefresh-target=label]")
    assert label, "#{path}'s control has no label"
    { interval: body["data-autorefresh-interval-value"], action: button["data-action"],
      class: button["class"], label: label.text.strip }
  end
end

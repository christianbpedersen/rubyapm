require "application_system_test_case"

# Acceptance: times in lists and headers are in the viewer's time zone, the
# same one the charts use, and say which.
#
# The server clock is frozen at 2026-01-15 01:00:00 UTC and rows are stored at
# exact instants; the browser's time zone is set per test. Copenhagen is UTC+1
# in January.
class ViewerTimeZoneTest < ApplicationSystemTestCase
  PASSWORD = "correct horse battery staple"
  COPENHAGEN = "Europe/Copenhagen"

  # The ticket asks for the zone's "name or offset" and fixes no format. No
  # "UTC+1" here: in Copenhagen the pages must not say "UTC".
  COPENHAGEN_ZONE = %r{\bCET\b|\bGMT ?\+0?1(?::00)?\b|(?<![\d:])\+0?1:00\b|\+0100\b|Europe/Copenhagen|Central European (?:Standard )?Time}
  UTC_ZONE = %r{\bUTC\b|\bGMT\b|\+00:?00\b|Coordinated Universal Time}

  TX = "OrdersController#index"
  SQL_KEY = "ordersbystatus"

  setup do
    travel_to Time.utc(2026, 1, 15, 1, 0, 0)

    @app = App.create!(name: "shop")
    @trace = create_trace(at(0, 45, Rational("45.123")))
    @group = ErrorGroup.create!(app_id: @app.id, fingerprint: "boom", error_class: "RuntimeError", message: "boom",
                                total_count: 1, first_seen_at: at(0, 45), last_seen_at: at(0, 45))
    ErrorRollup.insert_all([ { app_id: @app.id, ts: at(0, 45), fingerprint: "boom", tx_type: "web", tx_name: TX, count: 1 } ],
                           record_timestamps: false)
    SqlStatement.create!(app_id: @app.id, key: SQL_KEY, sql: "SELECT * FROM orders WHERE status = ?", operation: "SELECT",
                         table_name: "orders", first_seen_at: at(0, 45), last_seen_at: at(0, 45))
    @slow = create_slow_query(at(0, 45, 50))
    @deployment = Deployment.create!(app_id: @app.id, revision: "abc123def456", deployed_at: at(0, 30), hostname: "web-1")
    @incident = create_incident(opened_at: at(0, 20), closed_at: at(0, 40))

    User.create!(email: "admin@example.com", role: "admin", password: PASSWORD)
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
  end

  # --- traces on the error, overview and transaction pages -------------------

  test "Copenhagen: the error page lists a 00:45:45 UTC trace as 01:45:45 and names the zone" do
    browse_from COPENHAGEN
    visit app_error_path(@app, @group.fingerprint)

    assert_listed_in_copenhagen app_trace_path(@app, @trace), "01:45:45", @trace.ts
  end

  test "Copenhagen: the overview lists a 00:45:45 UTC trace as 01:45:45 and names the zone" do
    browse_from COPENHAGEN
    visit app_path(@app)

    assert_listed_in_copenhagen app_trace_path(@app, @trace), "01:45:45", @trace.ts
  end

  test "Copenhagen: the transaction page lists traces and slow query samples in local time" do
    browse_from COPENHAGEN
    visit app_transaction_path(@app, type: "web", name: TX)

    assert_listed_in_copenhagen app_trace_path(@app, @trace), "01:45:45", @trace.ts
    assert_listed_in_copenhagen app_slow_query_path(@app, @slow), "01:45:50", @slow.ts
  end

  # --- slow query lists, SQL statement page, headers -------------------------

  test "Copenhagen: the slow query list shows local time and the zone" do
    browse_from COPENHAGEN
    visit app_slow_queries_path(@app)

    assert_listed_in_copenhagen app_slow_query_path(@app, @slow), "01:45:50", @slow.ts
  end

  test "Copenhagen: the SQL statement page shows local time and the zone" do
    browse_from COPENHAGEN
    visit app_sql_path(@app, SQL_KEY)

    assert_listed_in_copenhagen app_slow_query_path(@app, @slow), "01:45:50", @slow.ts
  end

  test "Copenhagen: the trace header shows local time and the zone" do
    browse_from COPENHAGEN
    visit app_trace_path(@app, @trace)

    assert_copenhagen_page "01:45:45", not_shown: "00:45:45"
  end

  test "Copenhagen: the slow query header and its trace link show local time and the zone" do
    browse_from COPENHAGEN
    visit app_slow_query_path(@app, @slow)

    assert_copenhagen_page "01:45:50", /at 01:45:45/, not_shown: /00:45:(45|50)/
  end

  # --- deployments, incidents, zoom pill -------------------------------------

  test "Copenhagen: the deployment list shows local time and the zone" do
    browse_from COPENHAGEN
    visit app_deployments_path(@app)

    assert_copenhagen_page "01:30", not_shown: "00:30"
  end

  test "Copenhagen: the deployment page shows the deploy and the overlapping incident in local time" do
    browse_from COPENHAGEN
    visit app_deployment_path(@app, @deployment)

    assert_copenhagen_page "01:30:00", /01:20\s*[–-]\s*01:40/, not_shown: /00:(20|30|40)/
  end

  test "Copenhagen: the incident history shows local time and the zone" do
    browse_from COPENHAGEN
    visit app_alerts_path(@app)

    assert_copenhagen_page "01:20", not_shown: "00:20"
  end

  test "Copenhagen: the zoom pill shows the zoomed window in local time and the zone" do
    browse_from COPENHAGEN
    visit app_path(@app, from: at(0, 40).to_i, to: at(0, 55).to_i)

    assert_selector "a.zoomed", text: /01:40\s*[–-]\s*01:55/
    assert_copenhagen_page not_shown: /00:(40|55)/
  end

  # --- the offset belongs to the time shown, not to today --------------------

  test "Copenhagen: a time that falls on the next local day shows that day" do
    trace = create_trace(Time.utc(2026, 1, 14, 23, 30, 15))
    slow = create_slow_query(Time.utc(2026, 1, 14, 23, 30, 20))
    next_day = /2026-01-15|\b01-15\b|\b15 Jan|\bJan 15/
    browse_from COPENHAGEN

    visit app_trace_path(@app, trace)
    assert_selector ".page-head", text: "00:30:15"
    assert_selector ".page-head", text: next_day

    visit app_slow_query_path(@app, slow)
    assert_selector ".page-head", text: "00:30:20"
    assert_selector ".page-head", text: next_day
  end

  test "Copenhagen: a summer time is shown with the summer offset" do
    trace = create_trace(Time.utc(2025, 7, 15, 10, 15, 30))
    browse_from COPENHAGEN

    visit app_trace_path(@app, trace)

    assert_selector ".page-head", text: "12:15:30"
  end

  # --- auto-refresh ----------------------------------------------------------
  # Each test adds a row after the page has loaded and waits for the page's own
  # 10 s auto-refresh to bring it in.

  test "Copenhagen: the error page's times stay local after an auto-refresh" do
    browse_from COPENHAGEN
    visit app_error_path(@app, @group.fingerprint)
    assert_text "01:45:45"

    later = create_trace(at(0, 50, 5))
    wait_for_refresh app_trace_path(@app, later)

    assert_copenhagen_page "01:45:45", "01:50:05", not_shown: /00:(45:45|50:05)/
  end

  test "Copenhagen: the overview's times and zoom pill stay local after an auto-refresh" do
    browse_from COPENHAGEN
    visit app_path(@app, from: at(0, 40).to_i, to: at(0, 55).to_i)
    assert_text "01:45:45"

    later = create_trace(at(0, 50, 5))
    wait_for_refresh app_trace_path(@app, later)

    assert_copenhagen_page "01:45:45", "01:50:05", /01:40\s*[–-]\s*01:55/, not_shown: /00:(40|45:45|50:05|55)/
  end

  test "Copenhagen: the slow query list stays local after an auto-refresh" do
    browse_from COPENHAGEN
    visit app_slow_queries_path(@app)
    assert_text "01:45:50"

    later = create_slow_query(at(0, 50, 5))
    wait_for_refresh app_slow_query_path(@app, later)

    assert_copenhagen_page "01:45:50", "01:50:05", not_shown: /00:(45:50|50:05)/
  end

  test "Copenhagen: the incident history stays local after an auto-refresh" do
    browse_from COPENHAGEN
    visit app_alerts_path(@app)
    assert_text "01:20"

    later = create_incident(opened_at: at(0, 50), closed_at: at(0, 52))
    wait_for_refresh incident_row_link(later)

    assert_copenhagen_page "01:20", "01:50", not_shown: /00:(20|50)/
  end

  # --- a viewer in UTC sees the clock times shown today ----------------------

  test "UTC: every page shows the same clock times as today, with the zone" do
    browse_from "UTC"

    {
      app_error_path(@app, @group.fingerprint) => [ "00:45:45" ],
      app_path(@app) => [ "00:45:45" ],
      app_transaction_path(@app, type: "web", name: TX) => [ "00:45:45", "00:45:50" ],
      app_slow_queries_path(@app) => [ "00:45:50" ],
      app_sql_path(@app, SQL_KEY) => [ "00:45:50" ],
      app_trace_path(@app, @trace) => [ "00:45:45.123" ],
      app_slow_query_path(@app, @slow) => [ "00:45:50", /at 00:45:45/ ],
      app_deployments_path(@app) => [ "00:30" ],
      app_deployment_path(@app, @deployment) => [ "00:30:00", /00:20\s*[–-]\s*00:40/ ],
      app_alerts_path(@app) => [ "00:20" ],
      app_path(@app, from: at(0, 40).to_i, to: at(0, 55).to_i) => [ /00:40\s*[–-]\s*00:55/ ]
    }.each { |path, times| assert_utc_page path, *times }
  end

  private

  # An instant on the frozen day, in UTC.
  def at(hour, min, sec = 0)
    Time.utc(2026, 1, 15, hour, min, sec)
  end

  def create_trace(ts)
    Trace.create!(app_id: @app.id, ts: ts, tx_type: "web", tx_name: TX, duration: 900, uri: "/orders", status: 500,
                  error_class: "RuntimeError", segment_count: 1, hostname: "web-1", breakdown: { "controller" => 900 },
                  tree: [ "Controller/#{TX}", "controller", 0, 900, [] ], attrs: {})
  end

  def create_slow_query(ts)
    SlowQuery.create!(app_id: @app.id, ts: ts, key: SQL_KEY, duration: 250, tx_type: "web", tx_name: TX, uri: "/orders",
                      hostname: "web-1", location: "app/models/order.rb:12", backtrace: [ "app/models/order.rb:12" ])
  end

  def create_incident(opened_at:, closed_at:)
    policy = @app.alert_policies.order(:id).first
    Incident.create!(app_id: @app.id, alert_policy: policy, opened_at: opened_at, closed_at: closed_at,
                     threshold: policy.threshold, opened_value: 0.5, peak_value: 0.4, last_value: 0.5)
  end

  # Signs in through the login form, then puts the browser in +zone+.
  def browse_from(zone)
    browser = page.driver.browser
    browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
    browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: zone)

    visit login_path
    find("input[name=email]").set("admin@example.com")
    find("input[name=password]").set(PASSWORD)
    find("form [type=submit]").click
    assert_current_path root_path

    offset = evaluate_script("new Date(Date.UTC(2026, 0, 15)).getTimezoneOffset()")
    assert_equal(zone == COPENHAGEN ? -60 : 0, offset, "the browser is not in #{zone}")
  end

  # The page shows every one of +times+, none of +not_shown+, names the
  # Copenhagen zone and nowhere says "UTC".
  def assert_copenhagen_page(*times, not_shown:)
    times.each { |time| assert_text time }
    assert_no_text not_shown
    assert_text COPENHAGEN_ZONE
    assert_no_text(/\bUTC\b/)
  end

  # A time cell: the row's link reads +time+, and the cell still sorts by the
  # instant itself.
  def assert_listed_in_copenhagen(path, time, instant)
    link = %(td a[href^="#{path}"])
    assert_selector link, text: time
    cell = first(link, text: time).find(:xpath, "./ancestor::td[1]")
    assert_in_delta instant.to_f, cell["data-sort-value"].to_f, 0.001, "time cells keep data-sort-value"

    utc = instant.utc.strftime("%H:%M:%S")
    assert_copenhagen_page time, not_shown: utc
  end

  def assert_utc_page(path, *times)
    visit path
    times.each { |time| assert_text time }
    assert_text UTC_ZONE
  end

  def incident_row_link(incident)
    zoom = incident.zoom_range
    "from=#{zoom[:from]}&to=#{zoom[:to]}"
  end

  # +href_part+ appears in a link once the auto-refresh has morphed in the
  # new row.
  def wait_for_refresh(href_part)
    assert_selector %(a[href*="#{href_part}"]), minimum: 1, wait: 25
  end
end

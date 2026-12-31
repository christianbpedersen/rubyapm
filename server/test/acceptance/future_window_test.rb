require "test_helper"

# A time window that reaches past now shows no false drop to zero.
#
# The clock is frozen, and traffic is steady: every minute from FROM up to now
# has the same requests and jobs, sent by the real agent through the ingest API.
class FutureWindowTest < ActionDispatch::IntegrationTest
  include AgentHelpers

  # A time bin is shown once it has closed and had this long to arrive, the
  # rule `range=` windows already follow.
  ARRIVAL = 15

  INDEX = "OrdersController#index".freeze
  GQL = "GraphQL/query orders".freeze
  SQL = "SELECT * FROM orders WHERE id = 1".freeze

  # Per minute of traffic.
  INDEX_PER_MIN = 20
  GQL_PER_MIN = 2
  WEB_PER_MIN = INDEX_PER_MIN + GQL_PER_MIN
  JOBS_PER_MIN = 4

  # FROM is on a minute; "now" is 12.5 minutes later; `to` is 17 minutes after
  # FROM, so 4.5 minutes of the window have not happened yet.
  MINUTES = 13 # minutes 0..12 have traffic
  ELAPSED = 12.5

  setup do
    RubyAPM.reset!
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.trace_threshold = 0
    RubyAPM.config.slow_query_threshold = 50
    @shop = App.create!(name: "Shop", api_key: "nf_test")
    user = User.create!(email: "window@example.com", role: "member")
    @bearer = "Bearer #{ApiToken.issue!(kind: "personal", user: user, name: "test").token}"

    @from = Time.at(((Time.now.to_i - 2.hours.to_i) / 3600) * 3600 + 600).utc
    @now = @from + (ELAPSED * 60).to_i
    @to = @from + 17.minutes
    send_traffic
    travel_to @now
  end

  # --- series -------------------------------------------------------------

  test "REST timeseries of a future window stops at the last bin that closed and arrived" do
    # :10 past the minute: the previous minute has closed but not yet arrived.
    # :30 past the minute: it has.
    { 12 * 60 + 10 => 10, 12 * 60 + 30 => 11 }.each do |offset, last_minute|
      travel_to @from + offset
      body = api("/apps/Shop/timeseries", from: @from.iso8601, to: @to.iso8601)
      assert_equal 60, body["step_seconds"]
      expected = (0..last_minute).map { |m| (@from + m.minutes).iso8601 }
      assert_equal expected, body["points"].map { |p| p["t"] }, "at #{Time.now.utc.strftime('%T')}"
      assert_equal [WEB_PER_MIN.to_f] * expected.size, body["points"].map { |p| p["rpm"] }

      live = api("/apps/Shop/timeseries", range: "30m")
      assert_equal live["points"].last["t"], body["points"].last["t"], "same rule as range= windows"
    end
  end

  test "a window ending far in the future, with wider bins, has no unclosed points either" do
    [[@now - 3.hours, @now + 1.hour], [@from, @now + 2.days]].each do |from, to|
      body = api("/apps/Shop/timeseries", from: from.iso8601, to: to.iso8601)
      step = body["step_seconds"]
      last = Time.iso8601(body["points"].last["t"]).to_i
      assert_operator last + step, :<=, @now.to_i - ARRIVAL, "last bin has not closed and arrived (#{from}..#{to})"
      assert_operator last + 2 * step, :>, @now.to_i - ARRIVAL, "a closed bin is missing (#{from}..#{to})"
    end
  end

  test "MCP timeseries of a future window has no unclosed points" do
    body = tool("apm_timeseries", app: "Shop", from: @from.iso8601, to: @to.iso8601)
    assert_equal (@from + 11.minutes).iso8601, body["points"].last["t"]
    assert_equal WEB_PER_MIN.to_f, body["points"].last["rpm"]
  end

  test "no chart on any dashboard page has a point for a time bin that has not closed" do
    sign_in
    key = SqlStatement.find_by!(app_id: @shop.id).key
    fingerprint = ErrorGroup.find_by!(app_id: @shop.id).fingerprint
    window = { from: @from.to_i, to: @to.to_i }
    paths = [
      app_path(@shop, **window), app_path(@shop, **window, type: "job"),
      app_transactions_path(@shop, **window), app_transaction_path(@shop, type: "web", name: INDEX, **window),
      app_database_path(@shop, **window), app_sql_path(@shop, key, **window),
      app_slow_queries_path(@shop, **window), app_segments_path(@shop, **window),
      app_segment_path(@shop, name: "Custom/PricingService#quote", **window),
      app_external_path(@shop, **window), app_external_host_path(@shop, "api.stripe.com", **window),
      app_graphql_path(@shop, **window), app_errors_path(@shop, **window),
      app_error_path(@shop, fingerprint, **window)
    ]
    paths.each { |path| assert_only_closed_bins(path) }
  end

  test "the charts of a fresh deploy's window have no unclosed points" do
    Deployment.delete_all
    deploy = Deployment.create!(app: @shop, revision: "abc1234", deployed_at: @from + 6.minutes, hostname: "web-1")
    sign_in
    assert_only_closed_bins(app_deployment_path(@shop, deploy))
  end

  # --- per-minute figures ---------------------------------------------------

  test "REST per-minute figures of a future window divide by the minutes from `from` to now" do
    window = { from: @from.iso8601, to: @to.iso8601 }

    overview = api("/apps/Shop/overview", **window)
    assert_rpm WEB_PER_MIN, overview["web"]["rpm"]
    assert_rpm JOBS_PER_MIN, overview["jobs"]["rpm"]
    assert_rpm INDEX_PER_MIN, overview["top_transactions"].find { |t| t["name"] == INDEX }["rpm"]

    rows = api("/apps/Shop/transactions", **window)["transactions"]
    assert_rpm INDEX_PER_MIN, rows.find { |t| t["name"] == INDEX }["rpm"]
    assert_rpm GQL_PER_MIN, rows.find { |t| t["name"] == GQL }["rpm"]

    detail = api("/apps/Shop/transaction", name: INDEX, **window)
    assert_rpm INDEX_PER_MIN, detail["summary"]["rpm"]
    assert_rpm INDEX_PER_MIN, detail["sql"].first["rpm"]

    statement = api("/apps/Shop/sql", **window)["statements"].first
    assert_rpm INDEX_PER_MIN, statement["rpm"]
    assert_rpm INDEX_PER_MIN, api("/apps/Shop/sql/#{statement['key']}", **window)["stats"]["rpm"]

    host = api("/apps/Shop/external", **window)["hosts"].first
    assert_rpm INDEX_PER_MIN, host["rpm"]
    assert_rpm INDEX_PER_MIN, host["endpoints"].first["rpm"]
  end

  test "MCP per-minute figures of a future window divide by the minutes from `from` to now" do
    window = { app: "Shop", from: @from.iso8601, to: @to.iso8601 }

    overview = tool("apm_app_overview", **window)
    assert_rpm WEB_PER_MIN, overview["web"]["rpm"]
    assert_rpm JOBS_PER_MIN, overview["jobs"]["rpm"]
    assert_rpm INDEX_PER_MIN, tool("apm_transactions", **window)["transactions"].find { |t| t["name"] == INDEX }["rpm"]
    assert_rpm INDEX_PER_MIN, tool("apm_transaction_detail", **window, name: INDEX)["summary"]["rpm"]
    assert_rpm INDEX_PER_MIN, tool("apm_sql", **window)["statements"].first["rpm"]
    assert_rpm INDEX_PER_MIN, tool("apm_external_services", **window)["hosts"].first["rpm"]
  end

  test "a window clamped from far in the future still divides by the minutes up to now" do
    overview = api("/apps/Shop/overview", from: @from.iso8601, to: (@now + 2.days).iso8601)
    assert_rpm WEB_PER_MIN, overview["web"]["rpm"]
  end

  test "dashboard tiles and tables of a future window show rates up to now" do
    sign_in
    window = { from: @from.to_i, to: @to.to_i }
    key = SqlStatement.find_by!(app_id: @shop.id).key

    get app_path(@shop, **window)
    assert_equal shown(WEB_PER_MIN), tile("Throughput")
    assert_row_shows INDEX, INDEX_PER_MIN
    assert_row_shows "api.stripe.com", INDEX_PER_MIN

    get app_path(@shop, **window, type: "job")
    assert_equal shown(JOBS_PER_MIN), tile("Throughput")

    get app_transactions_path(@shop, **window)
    assert_row_shows INDEX, INDEX_PER_MIN
    assert_row_shows GQL, GQL_PER_MIN

    get app_transaction_path(@shop, type: "web", name: INDEX, **window)
    assert_equal shown(INDEX_PER_MIN), tile("Throughput")

    get app_database_path(@shop, **window)
    assert_row_shows "orders", INDEX_PER_MIN

    get app_sql_path(@shop, key, **window)
    assert_equal shown(INDEX_PER_MIN), tile("Calls")

    get app_segments_path(@shop, **window)
    assert_row_shows "PricingService", INDEX_PER_MIN

    get app_segment_path(@shop, name: "Custom/PricingService#quote", **window)
    assert_equal shown(INDEX_PER_MIN), tile("Calls")

    get app_external_path(@shop, **window)
    assert_equal shown(INDEX_PER_MIN), tile("Calls")
    assert_row_shows "api.stripe.com", INDEX_PER_MIN

    get app_external_host_path(@shop, "api.stripe.com", **window)
    assert_equal shown(INDEX_PER_MIN), tile("Calls")
  end

  # --- investigating an incident --------------------------------------------

  test "an open incident's investigate link shows traffic still arriving" do
    incident = incident!(closed_at: nil)
    sign_in

    [app_alerts_path(@shop), app_path(@shop)].each do |page|
      get page
      assert_response :success
      link = css_select("a").find { |a| a.text.strip.match?(/\Ainvestigate →\z/i) }
      assert link, "no investigate link on #{page}"
      get link["href"]
      assert_response :success

      throughput = time_charts.find { |c| c["unit"] == "rpm" }
      web, jobs = %w[Web Jobs].map { |label| throughput["datasets"].find { |d| d["label"] == label }["data"] }
      assert_equal WEB_PER_MIN, web.last, "Web throughput must not fall to zero (incident #{incident.id})"
      assert_equal JOBS_PER_MIN, jobs.last, "Jobs throughput must not fall to zero"
      assert_only_closed_bins(link["href"])
    end
  end

  test "a recently closed incident's investigate link has no unclosed points" do
    incident!(closed_at: @now - 1.minute)
    sign_in
    get app_alerts_path(@shop)
    link = css_select("a").find { |a| a.text.strip.match?(/\Ainvestigate →\z/i) }
    assert link, "no investigate link in the incident history"
    assert_only_closed_bins(link["href"])
  end

  # --- windows that must not change -----------------------------------------

  # These describe today's behaviour and pass before the change.
  test "a window that ends in the past keeps its series and figures" do
    # Ending on a minute well in the past, and ending seconds ago (inside the
    # arrival delay): both include the bin that holds `to`, and divide by to - from.
    [[@from + 10.minutes, 10], [@now - 10, 12]].each do |to, last_minute|
      window = { from: @from.iso8601, to: to.iso8601 }
      points = api("/apps/Shop/timeseries", **window)["points"]
      assert_equal (0..last_minute).map { |m| (@from + m.minutes).iso8601 }, points.map { |p| p["t"] }
      assert_equal [WEB_PER_MIN.to_f] * (last_minute + 1), points.map { |p| p["rpm"] }

      web = api("/apps/Shop/overview", **window)["web"]
      count = WEB_PER_MIN * (last_minute + 1)
      assert_equal count, web["requests"]
      assert_in_delta count / ((to - @from) / 60.0), web["rpm"], 0.006
    end
  end

  test "a gap in the past stays zero" do
    TxRollup.where(app_id: @shop.id, ts: @from + 5.minutes).delete_all
    AppRollup.where(app_id: @shop.id, ts: @from + 5.minutes).delete_all
    points = api("/apps/Shop/timeseries", from: @from.iso8601, to: @to.iso8601)["points"]
    assert_equal 0.0, points[5]["rpm"]
    assert_equal WEB_PER_MIN.to_f, points[6]["rpm"]
  end

  test "deploy comparison windows stay half-open" do
    Deployment.delete_all
    deploy = Deployment.create!(app: @shop, revision: "abc1234", deployed_at: @from + 6.minutes, hostname: "web-1")
    cmp = api("/apps/Shop/deployments/#{deploy.id}", minutes: 5)
    # before is [1, 6) and after is [7, 12): five minutes each, never minute 6.
    %w[before after].each do |side|
      assert_equal WEB_PER_MIN * 5, cmp[side]["requests"], side
      assert_equal WEB_PER_MIN, cmp[side]["rpm"], side
    end
  end

  private

  def send_traffic
    MINUTES.times do |minute|
      travel_to @from + minute.minutes + 5
      INDEX_PER_MIN.times do |i|
        fake_request(INDEX, duration_ms: 100, sql: [[SQL, 80]], http: "api.stripe.com",
                            custom: "Custom/PricingService#quote", error: (ArgumentError.new("bad id") if i.zero?))
      end
      GQL_PER_MIN.times { fake_request(GQL, duration_ms: 50) }
      JOBS_PER_MIN.times { fake_job("ReportJob") }
      flush!
    end
  end

  def fake_job(name)
    txn = RubyAPM::Transaction.new(type: :job, name: name, uri: nil)
    RubyAPM::Transaction.current = txn
    txn.start_segment("Job/#{name}", :job, :j)
    backdate(txn.root, 40)
    RubyAPM::Transaction.current = nil
    txn.finish
    RubyAPM.aggregator.record(txn)
  end

  def incident!(closed_at:)
    policy = @shop.alert_policies.create!(name: "Web error rate high", metric: "error_rate", comparison: "above",
                                          threshold: 0.1, window_minutes: 5)
    Incident.create!(app: @shop, alert_policy: policy, opened_at: @now - 3.minutes, closed_at: closed_at,
                     threshold: 0.1, opened_value: 4.5, peak_value: 4.5, last_value: 4.5)
  end

  def api(path, **params)
    get "/api/v1#{path}", params: params, headers: { "Authorization" => @bearer }
    assert_response :success
    JSON.parse(response.body)
  end

  def tool(name, **args)
    post "/mcp", params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: args } }.to_json,
                 headers: { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                            "Authorization" => @bearer }
    assert_response :success
    result = JSON.parse(response.body)["result"]
    assert_not result["isError"], result.dig("content", 0, "text")
    JSON.parse(result.dig("content", 0, "text"))
  end

  # REST and MCP round rpm to two decimals.
  def assert_rpm(per_minute, actual)
    count = per_minute * MINUTES
    assert_in_delta count / ELAPSED, actual, 0.006, "#{count} calls over the #{ELAPSED} minutes from `from` to now"
  end

  # How the pages print the rate of something seen +per_minute+ times a minute.
  def shown(per_minute)
    ApplicationController.helpers.fmt_rpm(per_minute * MINUTES / ELAPSED)
  end

  def tile(label)
    assert_response :success
    found = css_select(".tile").find { |t| t.css(".label").text.strip == label }
    assert found, "no #{label} tile on #{request.fullpath}"
    found.css(".value").text.strip
  end

  # Some table row naming +text+ has a cell with that rate.
  def assert_row_shows(text, per_minute)
    assert_response :success
    cells = css_select("tbody tr").select { |r| r.text.include?(text) }.flat_map { |r| r.css("td").map { |td| td.text.strip } }
    assert_includes cells, shown(per_minute), "row #{text.inspect} on #{request.fullpath}"
  end

  # Configs of the charts on the current page whose x axis is time.
  def time_charts
    css_select("canvas[data-chart-config-value]")
      .map { |c| JSON.parse(c["data-chart-config-value"]) }
      .select { |c| c["x"] == "time" }
  end

  def assert_only_closed_bins(path)
    get path
    assert_response :success, path
    charts = time_charts
    assert charts.any?, "no time chart on #{path}"
    charts.each do |chart|
      labels = chart["labels"]
      assert labels.any?, "empty chart on #{path}"
      assert_operator labels.max + chart["step"], :<=, Time.now.to_i - ARRIVAL,
                      "#{path} has a point for a bin that has not closed and arrived"
      chart["datasets"].each do |d|
        assert_equal labels.size, d["data"].size, "#{path}: #{d['label']} has a different number of points from the axis"
      end
    end
  end
end

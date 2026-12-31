require "test_helper"

# A deploy with no web requests on one side shows no change figures: there is
# nothing to compare, so no zeros stand in for the missing data.
#
# The clock is frozen. Traffic is posted to the ingest API as agent payloads,
# so every figure on the page is known.
#
# The ticket fixes neither the message's wording nor its markup, so it is looked
# for as a sentence on the page that names the side ("before" / "after") and
# says it had no requests (or traffic).
class DeployWithoutTrafficTest < ActionDispatch::IntegrationTest
  DASH = "–".freeze
  ROWS = [ "Throughput", "Average response", "p95", "p99", "Error rate", "Apdex" ].freeze
  LAYERS = [ "Ruby (controller) per request", "View per request", "Database per request" ].freeze

  NO = '(?:\bno\b|\bzero\b|\bwithout\b|\bnot (?:have |get |receive |see |serve |record )?any\b|n[\'’]t (?:have |get |receive |see |serve |record )?any\b)'.freeze
  NONE = "#{NO}[^.;!?]{0,30}?\\b(?:requests?|traffic)\\b".freeze

  # One side's figures for a minute of traffic.
  BEFORE = { count: 60, ms: 100.0, errors: 0 }.freeze
  AFTER = { count: 90, ms: 200.0, errors: 9 }.freeze

  setup do
    travel_to Time.utc(2026, 6, 15, 12, 0, 30)
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    @at = Time.utc(2026, 6, 15, 11, 0, 0)
    @deploy = Deployment.create!(app: @shop, revision: "abc1234", deployed_at: @at, hostname: "web-1")
    sign_in
  end

  # --- no requests before ---------------------------------------------------

  test "with no requests before the deploy, every Change cell shows a dash" do
    traffic(@at + 5.minutes, **AFTER)
    open_deploy
    assert_no_change_figures
  end

  test "with no requests before the deploy, the Before values show a dash and the After values stay" do
    traffic(@at + 5.minutes, **AFTER)
    open_deploy
    assert_side_empty :before
    assert_side_shown :after, AFTER
  end

  test "with no requests before the deploy, the page says so" do
    traffic(@at + 5.minutes, **AFTER)
    open_deploy
    assert_says_no_requests "before"
  end

  # Traffic older than the window does not count: the app was quiet for over
  # 30 minutes before the deploy.
  test "a deploy after more than 30 quiet minutes has nothing to compare against" do
    traffic(@at - 45.minutes, **BEFORE)
    traffic(@at + 5.minutes, **AFTER)
    open_deploy
    assert_no_change_figures
    assert_side_empty :before
    assert_says_no_requests "before"

    # A wider window reaches that traffic, so there is something to compare.
    open_deploy(minutes: 60)
    assert_equal [ "100 ms", "200 ms", "+100 ms" ], summary_rows["Average response"]
  end

  test "background jobs alone are not web requests" do
    traffic(@at - 10.minutes, **BEFORE, type: "job")
    traffic(@at + 5.minutes, **AFTER)
    open_deploy
    assert_no_change_figures
    assert_side_empty :before
    assert_says_no_requests "before"
  end

  # --- no requests after ----------------------------------------------------

  test "with no requests after the deploy, every Change cell shows a dash" do
    traffic(@at - 10.minutes, **BEFORE)
    open_deploy
    assert_no_change_figures
  end

  test "with no requests after the deploy, the After values show a dash and the Before values stay" do
    traffic(@at - 10.minutes, **BEFORE)
    open_deploy
    assert_side_empty :after
    assert_side_shown :before, BEFORE
  end

  test "with no requests after the deploy, the page says so" do
    traffic(@at - 10.minutes, **BEFORE)
    open_deploy
    assert_says_no_requests "after"
  end

  test "a deploy made a moment ago, with no requests since, says the After side is empty" do
    @deploy.update!(deployed_at: Time.current - 20.seconds)
    traffic(Time.current - 10.minutes, **BEFORE)
    open_deploy
    assert_no_change_figures
    assert_side_empty :after
    assert_says_no_requests "after"
  end

  # --- no requests on either side -------------------------------------------

  test "with no requests on either side, the table holds only dashes and the page says so" do
    open_deploy
    assert_no_change_figures
    assert_side_empty :before
    assert_side_empty :after

    text = message_text
    both = text.match?(/\b(neither|either|both)\b[^.!?]*\b(side|before|after|window)/i) && text.match?(/\b(requests?|traffic)\b/i)
    each = [ "before", "after" ].all? { |side| says_no_requests?(text, side) }
    assert both || each, "the page doesn't say that neither side had requests: #{text}"
  end

  # --- traffic on both sides ------------------------------------------------

  # Passes before the change: it pins down what must stay as it is.
  test "with requests on both sides, the table is unchanged and no side is called empty" do
    traffic(@at - 10.minutes, **BEFORE)
    traffic(@at + 5.minutes, **AFTER)
    open_deploy

    assert_equal({
      "Throughput" => [ "2.0 rpm", "3.0 rpm", "+50%" ],
      "Average response" => [ "100 ms", "200 ms", "+100 ms" ],
      "p95" => [ "100 ms", "200 ms", "+100 ms" ],
      "p99" => [ "100 ms", "200 ms", "+100 ms" ],
      "Error rate" => [ "0.0%", "10.0%", "+10.0 pp" ],
      "Apdex" => [ "1.00", "0.50", "-0.50" ],
      "Ruby (controller) per request" => [ "50 ms", "100 ms", "+50 ms" ],
      "View per request" => [ "20 ms", "40 ms", "+20 ms" ],
      "Database per request" => [ "30 ms", "60 ms", "+30 ms" ]
    }, summary_rows)

    text = message_text
    [ "before", "after" ].each do |side|
      assert_not says_no_requests?(text, side), "both sides have requests, but the page says #{side} has none: #{text}"
    end
  end

  private

  # Posts one minute of traffic, dated +at+, as the agent would.
  def traffic(at, count:, ms:, errors:, type: "web")
    total = count * ms
    transaction = {
      type: type, name: "OrdersController#index", count: count, total: total, min: ms, max: ms,
      sumsq: count * ms * ms, errors: errors, apdex: ms > 100 ? [ 0, count, 0 ] : [ count, 0, 0 ],
      hist: { (ms > 100 ? "35" : "31") => count },
      breakdown: { controller: total * 0.5, view: total * 0.2, database: total * 0.3 }
    }
    bucket = { id: SecureRandom.uuid, ts: (at.to_i / 60) * 60, transactions: [ transaction ] }
    post "/api/v1/ingest", params: { v: 1, app: @shop.name, buckets: [ bucket ] }.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{@shop.api_key}" }
    assert_response :accepted
  end

  def open_deploy(**params)
    get "/apps/#{@shop.to_param}/deployments/#{@deploy.id}", params: params
    assert_response :success
  end

  # { row label => [before, after, change] } of the summary table.
  def summary_rows
    table = css_select("table").find { |t| t.at_css("thead th")&.text&.strip == "Web requests" }
    assert table, "no \"Web requests\" table"
    table.css("tbody tr").to_h do |row|
      label, *cells = row.css("td").map { |td| td.text.squish }
      [ label, cells ]
    end
  end

  def assert_no_change_figures
    rows = summary_rows
    assert_empty ROWS - rows.keys, "rows missing from the summary table"
    assert_equal rows.keys.to_h { |label| [ label, DASH ] }, rows.transform_values { |c| c[2] }, "Change column"
  end

  def assert_side_empty(side)
    column = side == :before ? 0 : 1
    rows = summary_rows
    assert_equal rows.keys.to_h { |label| [ label, DASH ] }, rows.transform_values { |c| c[column] }, "#{side} column"
  end

  # The side that does have traffic keeps its figures, layers included.
  def assert_side_shown(side, figures)
    column = side == :before ? 0 : 1
    rows = summary_rows
    assert_empty LAYERS - rows.keys, "layer rows missing from the summary table"
    (ROWS + LAYERS).each { |label| assert_not_equal DASH, rows[label][column], "#{side} #{label}" }
    assert_equal "#{figures[:count] / 30.0} rpm", rows["Throughput"][column]
    assert_equal "#{figures[:ms].to_i} ms", rows["Average response"][column]
    assert_equal "#{(figures[:errors] * 100.0 / figures[:count]).round(2)}%", rows["Error rate"][column]
  end

  # What the page says outside the column headings, the charts and the
  # per-transaction table (which has its own "not enough traffic" line).
  def message_text
    content = css_select("main .content").first.dup
    content.css("thead, script, .grid").remove
    content.css(".panel").each { |p| p.remove if p.at_css("h2")&.text&.strip == "Biggest changes by transaction" }
    content.text.squish
  end

  def says_no_requests?(text, side)
    text.match?(/#{NONE}[^.;!?]*\b#{side}\b/i) || text.match?(/\b#{side}\b[^.;!?]*#{NONE}/i)
  end

  def assert_says_no_requests(side)
    text = message_text
    assert says_no_requests?(text, side), "the page doesn't say there were no requests #{side} the deploy: #{text}"
  end
end

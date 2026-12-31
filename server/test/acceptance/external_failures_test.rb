require "test_helper"
require "socket"
require "ruby_apm/instrumentation/net_http"

# Acceptance: External APIs pages, REST and MCP show which calls are failing.
#
# Data comes from the real agent making real Net::HTTP calls, sent through the
# ingest API. The ticket names no wire or JSON fields, so the tests find them
# by the values they carry.
class ExternalFailuresTest < ActionDispatch::IntegrationTest
  include AgentHelpers

  # Fields that exist before this change.
  V1_SEGMENT_KEYS = %w[name cat count total excl min max txns].freeze
  V1_HOST_KEYS = %w[host rpm avg max share_of_response_time_pct endpoints].freeze

  FAILING = "127.0.0.1"
  HEALTHY = "localhost"

  # A dependency on a real socket: answers /status/NNN, hangs on /slow.
  class Upstream
    attr_reader :port

    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      @threads = []
      @acceptor = Thread.new do
        loop { @threads << Thread.new(@server.accept) { |socket| serve(socket) } }
      rescue IOError, SystemCallError
        # closed
      end
    end

    def close
      @server.close
      [@acceptor, *@threads].each { |t| t.kill.join }
    end

    private

    def serve(socket)
      line = socket.gets.to_s
      length = 0
      while (header = socket.gets) && header != "\r\n"
        length = header.split(":", 2).last.to_i if header.downcase.start_with?("content-length:")
      end
      socket.read(length) if length.positive?

      path = line.split[1].to_s
      if path == "/slow"
        sleep 5
      elsif (code = path[%r{\A/status/(\d+)\z}, 1])
        socket.write("HTTP/1.1 #{code} Status\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      end
    ensure
      socket.close
    end
  end

  setup do
    RubyAPM.reset!
    RubyAPM.config.app_name = "Shopwell"
    RubyAPM::Instrumentation::NetHttp.install!
    @shop = App.create!(name: "Shopwell", api_key: "nf_test")
    user = User.create!(email: "api@example.com", role: "member")
    @bearer = "Bearer #{ApiToken.issue!(kind: "personal", user: user, name: "test").token}"
    @upstream = Upstream.new
  end

  teardown do
    @upstream.close
    RubyAPM.reset!
  end

  # --- External APIs list --------------------------------------------------

  test "the list shows failed calls and failure rate per host" do
    send_mixed_traffic

    sign_in
    get "/apps/#{@shop.id}/external"
    assert_response :success

    failing = failure_cells("table", FAILING)
    assert_match(/(?<![\d.])7(?![\d.%])/, failing, "7 failed calls")
    assert_match rate_43_75, failing, "7 of 16 calls failed"

    healthy = failure_cells("table", HEALTHY)
    assert_match(/(?<![\d.])0(?![\d.])/, healthy)
    refute_match(/[1-9]/, healthy, "the healthy host has no failures")
  end

  # --- host page -----------------------------------------------------------

  test "the host page shows failed calls and failure rate totals" do
    send_mixed_traffic

    sign_in
    get "/apps/#{@shop.id}/external/#{FAILING}"
    assert_response :success

    tiles = css_select(".tile").map { |t| text_of(t) }.grep(/fail/i).join(" | ")
    assert tiles.present?, "a tile about failures"
    assert_match(/(?<![\d.])7(?![\d.%])/, tiles, "7 failed calls")
    assert_match rate_43_75, tiles, "7 of 16 calls failed"
  end

  test "the host page charts failures over time" do
    now = Time.current
    minutes = [12, 8, 4].map { |ago| (now - ago.minutes).beginning_of_minute + 1.second }
    [5, 0, 2].zip(minutes).each do |failures, at|
      travel_to(at) do
        transaction("CheckoutsController#create") do
          failures.times { call(FAILING, "/status/502") }
          (10 - failures).times { call(FAILING, "/status/200") }
        end
        flush!
      end
    end

    sign_in
    get "/apps/#{@shop.id}/external/#{FAILING}?range=1h"
    assert_response :success

    values = failure_chart_values
    bad, quiet, less_bad = minutes.map { |at| values[at.beginning_of_minute.to_i].to_f }
    assert_operator bad, :>, 0
    assert_operator less_bad, :>, 0
    assert_equal 0.0, quiet, "no failures in a minute where every call succeeded"
    assert_in_delta 2.5, bad / less_bad, 0.05, "5 failures against 2"
  end

  test "the host page shows failures per calling transaction" do
    transaction("CheckoutsController#create") do
      7.times { call(FAILING, "/status/503") }
      2.times { call(FAILING, "/status/200") }
    end
    transaction("ProductsController#index") { 3.times { call(FAILING, "/status/200") } }
    flush!
    travel 3.minutes

    sign_in
    get "/apps/#{@shop.id}/external/#{FAILING}"
    assert_response :success

    assert_match(/(?<![\d.])7(?![\d.%])/, failure_cells("table", "CheckoutsController#create"))
    other = failure_cells("table", "ProductsController#index")
    refute_match(/[1-9]/, other, "this caller saw no failures")
  end

  # --- REST and MCP ----------------------------------------------------------

  test "the REST external endpoint returns the failure count and rate per host" do
    send_mixed_traffic
    assert_count_and_rate rest_hosts
  end

  test "the MCP external services tool returns the failure count and rate per host" do
    send_mixed_traffic

    post "/mcp", params: { jsonrpc: "2.0", id: 1, method: "tools/call",
                           params: { name: "apm_external_services", arguments: { app: "Shopwell" } } }.to_json,
                 headers: { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                            "Authorization" => @bearer }
    assert_response :success
    result = JSON.parse(response.body)["result"]
    refute result["isError"]
    assert_count_and_rate JSON.parse(result.dig("content", 0, "text"))["hosts"]
  end

  # --- storage ---------------------------------------------------------------

  test "failure counts survive compaction" do
    hour = 3.days.ago.beginning_of_hour
    [[5, 2], [30, 1]].each do |minute, failures|
      travel_to(hour + minute.minutes + 1.second) do
        transaction("CheckoutsController#create") do
          failures.times { call(FAILING, "/status/500") }
          (4 - failures).times { call(FAILING, "/status/200") }
        end
        flush!
      end
    end

    before = rest_hosts("?range=7d")
    count_key, rate_key = failure_fields(before.sole, count: 3, rate: 0.375)
    rows = SegmentRollup.where(app_id: @shop.id, category: "external")
    assert_equal 2, rows.count

    Compactor.run(older_than: 24.hours.ago, logger: nil)
    assert_equal 1, rows.count, "the two minute rows were folded into one"

    after = rest_hosts("?range=7d").sole
    assert_equal 3, after[count_key]
    assert_equal before.sole[rate_key], after[rate_key]
  end

  # --- older agents ------------------------------------------------------------

  test "payloads without the failure count are accepted and add calls but no failures" do
    transaction("CheckoutsController#create") do
      2.times { call(FAILING, "/status/500") }
      2.times { call(FAILING, "/status/200") }
    end
    doc = capture_document
    ingest(doc)

    # The same minute again, as an agent from before this change would send it.
    old = doc.deep_dup
    old["buckets"].each do |bucket|
      bucket["id"] = SecureRandom.uuid
      bucket["transactions"].each { |t| t["segments"].map! { |s| s.slice(*V1_SEGMENT_KEYS) } }
    end
    ingest(old)
    travel 3.minutes

    assert_equal 8, SegmentRollup.where(app_id: @shop.id, category: "external").sum(:count)
    failure_fields(rest_hosts.sole, count: 2, rate: 0.25)
  end

  test "an app on an older agent shows zero failures" do
    ts = (2.minutes.ago.to_i / 60) * 60
    segment = { "name" => "External/api.stripe.com/GET", "cat" => "external", "count" => 4, "total" => 40.0,
                "excl" => 40.0, "min" => 10.0, "max" => 10.0, "txns" => 4 }
    ingest("v" => 1, "agent" => "0.2.3", "app" => "Shopwell", "host" => "web-1", "pid" => 1, "sent_at" => Time.now.to_f,
           "buckets" => [{ "ts" => ts, "sql" => [], "errors" => [], "transactions" => [
             { "type" => "web", "name" => "CheckoutsController#create", "count" => 4, "total" => 80.0, "min" => 20.0,
               "max" => 20.0, "segments" => [segment] }
           ] }], "traces" => [], "slow_queries" => [])
    travel 3.minutes

    host = rest_hosts.sole
    added = host.except(*V1_HOST_KEYS)
    assert_operator added.size, :>=, 2, "failure count and rate fields, got #{host.keys.inspect}"
    assert added.values.any? { |v| v == 0 }, "zero failures: #{added.inspect}"

    sign_in
    get "/apps/#{@shop.id}/external"
    assert_response :success
    cells = failure_cells("table", "api.stripe.com")
    refute_match(/[1-9]/, cells)
  end

  private

  # 127.0.0.1: 16 calls, 7 failed (502s, a 500 on POST, a timeout), and two
  # 4xx that are not failures. localhost: 4 calls, none failed.
  def send_mixed_traffic
    transaction("CheckoutsController#create") do
      4.times { call(FAILING, "/status/502") }
      2.times { call(FAILING, "/status/500", verb: :post) }
      call(FAILING, "/slow", read_timeout: 0.2)
      7.times { call(FAILING, "/status/200") }
      2.times { call(FAILING, "/status/404") }
      4.times { call(HEALTHY, "/status/200") }
    end
    flush!
    travel 3.minutes # rollups count once their minute has closed
  end

  def transaction(name)
    txn = RubyAPM::Transaction.new(type: :web, name: name, uri: "/x")
    RubyAPM::Transaction.current = txn
    yield
  ensure
    RubyAPM::Transaction.current = nil
    txn.finish
    RubyAPM.aggregator.record(txn)
  end

  def call(host, path, verb: :get, read_timeout: 2)
    Net::HTTP.start(host, @upstream.port, read_timeout: read_timeout, max_retries: 0) do |http|
      verb == :post ? http.post(path, "") : http.get(path)
    end
  rescue Net::ReadTimeout
    nil # the app rescues it
  end

  def capture_document
    body = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |b| body = b; true }
    reporter.flush
    MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(body)).read)
  end

  def ingest(doc)
    post "/api/v1/ingest", params: doc.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer nf_test" }
    assert_response :accepted
  end

  def rest_hosts(query = "")
    get "/api/v1/apps/Shopwell/external#{query}", headers: { "Authorization" => @bearer }
    assert_response :success
    JSON.parse(response.body)["hosts"]
  end

  # Names of the fields holding the failure count and the rate (a percentage,
  # like the other *_pct fields, or a fraction).
  def failure_fields(host, count:, rate:)
    added = host.except(*V1_HOST_KEYS)
    count_key = added.keys.find { |k| added[k] == count }
    assert count_key, "a field with #{count} failed calls in #{host.except('endpoints').inspect}"
    rate_key = added.except(count_key).find do |_, v|
      v.is_a?(Numeric) && ((v - rate * 100).abs <= 0.06 || (v - rate).abs <= 0.001)
    end&.first
    assert rate_key, "a field with a failure rate of #{rate * 100}% in #{host.except('endpoints').inspect}"
    [count_key, rate_key]
  end

  def assert_count_and_rate(hosts)
    by_host = hosts.index_by { |h| h["host"] }
    count_key, rate_key = failure_fields(by_host.fetch(FAILING), count: 7, rate: 7.0 / 16)
    healthy = by_host.fetch(HEALTHY)
    assert_equal 0, healthy[count_key]
    assert_equal 0, healthy[rate_key].to_f
  end

  def rate_43_75
    /(?<![\d.])(43\.75|43\.8|44(\.0+)?)\s?%/
  end

  # Visible text, keeping adjacent elements apart.
  def text_of(node)
    node.xpath(".//text()").map(&:text).join(" ").squish
  end

  # Text of the failure columns in the row mentioning +label+.
  def failure_cells(selector, label)
    css_select(selector).each do |table|
      headers = table.css("thead th").map { |th| th.text.squish }
      columns = headers.each_index.select { |i| headers[i].match?(/fail/i) }
      row = table.css("tbody tr").find { |tr| tr.text.include?(label) }
      next if row.nil? || columns.empty?

      cells = row.css("td")
      return columns.map { |i| cells[i] ? text_of(cells[i]) : "" }.join(" | ")
    end
    flunk "no table with a failure column and a row for #{label}"
  end

  # { bin => value } from the chart(s) about failures: those whose panel
  # heading or series label mentions failures.
  def failure_chart_values
    values = Hash.new(0.0)
    found = false
    css_select(".panel").each do |panel|
      heading = panel.css("h2").text
      panel.css("canvas[data-chart-config-value]").each do |canvas|
        config = JSON.parse(canvas["data-chart-config-value"])
        series = config["datasets"].select { |d| d["label"].to_s.match?(/fail/i) }
        series = config["datasets"] if series.empty? && heading.match?(/fail/i)
        series.each do |dataset|
          found = true
          config["labels"].zip(dataset["data"]).each { |bin, v| values[bin] += v.to_f }
        end
      end
    end
    assert found, "a chart of failures over time"
    values
  end
end

require "test_helper"
require "ruby_apm"
require "socket"

# Acceptance: a developer reading a trace can spot the outbound call that broke
# the request, on the trace page, over the REST API and over MCP.
#
# The real agent makes real calls, its document goes through the ingest API, and
# the assertions read what the server answers. "Marked as failed" means a waterfall
# row that says "failed" in its text, or is styled with the dashboard's --bad
# colour (e.g. `badge bad`).
class TraceFailedCallsAcceptanceTest < ActionDispatch::IntegrationTest
  include AgentHelpers

  HOST = "127.0.0.1"
  # Words, because the agent redacts numbers in outbound paths.
  STATUS_PATHS = { "/ok" => 200, "/created" => 201, "/moved" => 302, "/invalid" => 400, "/missing" => 404,
                   "/limited" => 429, "/closed" => 499, "/broken" => 500, "/gateway" => 502, "/unavailable" => 503 }.freeze

  # A dependency on a real socket. The path says how it behaves.
  class Upstream
    attr_reader :port

    def initialize
      @server = TCPServer.new(HOST, 0)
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
      while (header = socket.gets) && header != "\r\n"; end

      path = line.split[1]
      case path
      when "/slow" then sleep 5
      when "/reset" then socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
      when *STATUS_PATHS.keys
        socket.write("HTTP/1.1 #{STATUS_PATHS[path]} Status\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      end
    ensure
      socket.close
    end
  end

  setup do
    RubyAPM.reset!
    RubyAPM.config.enabled = true
    RubyAPM.config.api_key = "nf_test"
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.endpoint = "http://127.0.0.1:1" # nothing leaves the test
    RubyAPM.config.flush_interval = 3_600          # only the test flushes
    RubyAPM.config.trace_threshold = 0
    RubyAPM.start!
    @shop = App.create!(name: "Shop", api_key: "nf_test")
    user = User.create!(email: "trace@example.com", role: "member")
    @bearer = "Bearer #{ApiToken.issue!(kind: "personal", user: user, name: "test").token}"
    @upstream = Upstream.new
  end

  teardown do
    @upstream.close
    RubyAPM.reset!
  end

  # --- the trace page -------------------------------------------------------

  test "a 5xx call is marked as failed and shows its status code" do
    show_trace(record_trace { get_path("/ok"); get_path("/gateway"); get_path("/unavailable") })

    { "/gateway" => "502", "/unavailable" => "503" }.each do |path, code|
      row = call_row(path)
      assert_marked row
      assert_includes visible(row), code
    end
    assert_not_marked call_row("/ok")
  end

  test "a rescued timeout in a successful request is marked and shows Net::ReadTimeout" do
    trace = record_trace do
      get_path("/ok")
      begin
        get_path("/slow", read_timeout: 0.2)
      rescue Net::ReadTimeout
        # the app copes
      end
    end
    assert_nil trace.error_class, "the request succeeded"
    show_trace(trace)

    row = call_row("/slow")
    assert_marked row
    assert_includes visible(row), "Net::ReadTimeout"
    assert_not_marked call_row("/ok")
  end

  test "a reset connection is marked and shows the exception class" do
    raised = nil
    show_trace(record_trace do
      get_path("/reset")
    rescue Errno::ECONNRESET, EOFError => e
      raised = e.class.name
    end)

    row = call_row("/reset")
    assert_marked row
    assert_includes visible(row), raised
  end

  test "a connection that could not be opened shows its host and exception class" do
    show_trace(record_trace { refused_call })

    row = connect_row
    assert_marked row
    assert_includes visible(row), HOST
    assert_includes visible(row), "Errno::ECONNREFUSED"
  end

  test "calls answered with 2xx to 4xx look as they do today" do
    good = STATUS_PATHS.select { |_, code| code < 500 }
    show_trace(record_trace do
      good.each_key { |path| get_path(path) }
      get_path("/broken")
    end)

    assert_marked call_row("/broken")
    good.each do |path, code|
      row = call_row(path)
      assert_not_marked row
      assert_equal "#{url(path)} → #{code}", row.at_css(".wf-sql").text.squish
    end
  end

  # --- agents that send no failure data -------------------------------------

  test "a trace from an older agent still renders with 5xx statuses marked" do
    calls = [["/ok", "200"], ["/missing", "404"], ["/broken", "500"], ["/gateway", "502"], ["/silent", nil]]
    children = calls.map do |path, status|
      ["External/pay.example.com/GET", "external", 1.0, 5.0, [], { "url" => "http://pay.example.com#{path}", "status" => status }]
    end
    children << ["External/down.example.com/CONNECT", "external", 40.0, 1.0, []] # no attrs at all
    ingest_legacy_trace(["Middleware/Rack", "middleware", 0.0, 100.0, children])
    show_trace(Trace.find_by!(app_id: @shop.id))

    { "/broken" => "500", "/gateway" => "502" }.each do |path, status|
      row = call_row(path)
      assert_marked row
      assert_includes visible(row), status
    end
    assert_not_marked call_row("/ok")
    assert_not_marked call_row("/missing")
    assert_includes visible(call_row("/silent")), "http://pay.example.com/silent"
    assert_includes visible(connect_row), "down.example.com"
  end

  # --- REST API and MCP ------------------------------------------------------

  test "the REST API and apm_trace report the same failure and exception class" do
    trace = record_trace do
      get_path("/ok")
      get_path("/missing")
      get_path("/gateway")
      begin
        get_path("/slow", read_timeout: 0.2)
      rescue Net::ReadTimeout
        # the app copes
      end
      refused_call
    end

    api = api_segments(trace)
    mcp = mcp_segments(trace)

    [api, mcp].each do |segments|
      bad_gateway = segment_for(segments, "/gateway")
      assert failure_reported?(bad_gateway), "502 reported as failed: #{bad_gateway}"
      assert_includes leaves(bad_gateway).map(&:to_s), "502"

      timeout = segment_for(segments, "/slow")
      assert failure_reported?(timeout), "timeout reported as failed: #{timeout}"
      assert_includes leaves(timeout), "Net::ReadTimeout"

      connect = segments.find { |s| s["name"] == "External/#{HOST}/CONNECT" }
      assert failure_reported?(connect), "refused connection reported as failed: #{connect}"
      assert_includes leaves(connect), "Errno::ECONNREFUSED"

      %w[/ok /missing].each do |path|
        good = segment_for(segments, path)
        assert_not failure_reported?(good), "#{path} is not a failure: #{good}"
      end
    end
    assert_equal api, mcp
  end

  private

  # --- driving the app under monitoring -------------------------------------

  def get_path(path, read_timeout: 2)
    Net::HTTP.start(HOST, @upstream.port, read_timeout: read_timeout, max_retries: 0) { |http| http.get(path) }
  end

  def refused_call
    server = TCPServer.new(HOST, 0)
    port = server.addr[1]
    server.close
    Net::HTTP.start(HOST, port) { |http| http.get("/x") }
  rescue Errno::ECONNREFUSED
    # the app copes
  end

  def url(path)
    "http://#{HOST}:#{@upstream.port}#{path}"
  end

  # One web request doing the block's calls, delivered to the server.
  def record_trace
    app = lambda do |_env|
      RubyAPM.set_transaction_name("OrdersController#create")
      yield
      [200, {}, []]
    end
    RubyAPM::Middleware.new(app).call(Rack::MockRequest.env_for("/orders"))
    flush!
    Trace.find_by!(app_id: @shop.id)
  end

  def ingest_legacy_trace(tree)
    now = Time.now.to_f
    doc = {
      v: 1, agent: "0.2.7", app: "Shop", env: "test", host: "web-1", pid: 1, sent_at: now, apdex_t: 500,
      booted_at: now - 60, buckets: [], slow_queries: [],
      traces: [{ tx_type: "web", tx: "OrdersController#create", ts: now, duration: 100.0, uri: "/orders", status: 200,
                 error: nil, segments: tree[4].size, breakdown: { external: 26.0 }, attributes: {}, tree: tree }]
    }
    post "/api/v1/ingest", params: doc.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer nf_test" }
    assert_response :accepted
  end

  # --- reading the trace page -----------------------------------------------

  def show_trace(trace)
    sign_in
    get "/apps/#{@shop.id}/traces/#{trace.id}"
    assert_response :success
  end

  def call_row(path)
    rows = css_select(".wf-row").select { |row| row.text.match?(/#{Regexp.escape(path)}(?![\w\/])/) }
    assert_equal 1, rows.size, "one waterfall row for #{path}"
    rows.first
  end

  def connect_row
    rows = css_select(".wf-row").select { |row| row.at_css(".wf-name").text.include?("/CONNECT") }
    assert_equal 1, rows.size, "one waterfall row for the connection"
    rows.first
  end

  def visible(row)
    row.text.squish
  end

  def marked?(row)
    return true if visible(row).match?(/\bfail/i)

    [row, *row.css("*")].any? do |el|
      el["style"].to_s.include?("--bad") || el["class"].to_s.split.any? { |name| bad_classes.include?(name) }
    end
  end

  # Class names that a stylesheet rule colours with --bad.
  def bad_classes
    @bad_classes ||= Dir[Rails.root.join("app/assets/stylesheets/**/*.css")].flat_map do |file|
      File.read(file).gsub(%r{/\*.*?\*/}m, "").scan(/([^{}]+)\{([^{}]*)\}/).flat_map do |selectors, body|
        next [] unless body.include?("var(--bad")

        # Of each selector, the classes of the element the rule colours and its ancestors,
        # leaving out the waterfall's own structural classes.
        selectors.scan(/\.([a-zA-Z][\w-]*)/).flatten - %w[wf-row wf-name wf-track wf-bar wf-dur wf-sql wf-toggle waterfall panel badge mono muted]
      end
    end.to_set
  end

  def assert_marked(row)
    assert marked?(row), "row is marked as failed: #{row.to_html.squish}"
  end

  def assert_not_marked(row)
    assert_not marked?(row), "row is not marked as failed: #{row.to_html.squish}"
  end

  # --- reading the API and MCP ----------------------------------------------

  def api_segments(trace)
    get "/api/v1/apps/#{@shop.id}/traces/#{trace.id}", headers: { "Authorization" => @bearer }
    assert_response :success
    response.parsed_body.fetch("segments")
  end

  def mcp_segments(trace)
    post "/mcp", params: { jsonrpc: "2.0", id: 1, method: "tools/call",
                           params: { name: "apm_trace", arguments: { app: "Shop", trace_id: trace.id } } }.to_json,
                 headers: { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                            "Authorization" => @bearer }
    assert_response :success
    result = JSON.parse(response.body).fetch("result")
    assert_not result["isError"], result.inspect
    JSON.parse(result.dig("content", 0, "text")).fetch("segments")
  end

  def segment_for(segments, path)
    found = segments.find { |s| leaves(s).include?(url(path)) }
    assert found, "a segment for #{path} in #{segments}"
    found
  end

  def leaves(value)
    case value
    when Hash then value.values.flat_map { |v| leaves(v) }
    when Array then value.flat_map { |v| leaves(v) }
    else [value]
    end
  end

  def failure_reported?(value)
    case value
    when Hash
      value.any? { |k, v| (k.to_s.match?(/fail|error/i) && v && v != 0) || failure_reported?(v) }
    when Array then value.any? { |v| failure_reported?(v) }
    else false
    end
  end
end

require "test_helper"
require "ruby_apm"

# End to end: the real agent records errors, its document goes through the
# ingest API, and each occurrence ends up as a row in error_events.
class ErrorEventsAcceptanceTest < ActionDispatch::IntegrationTest
  class OrderFailed < StandardError; end

  setup do
    RubyAPM.reset!
    RubyAPM.config.enabled = true
    RubyAPM.config.api_key = "nf_test"
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.endpoint = "http://127.0.0.1:1" # nothing leaves the test
    RubyAPM.config.flush_interval = 3_600          # only the test flushes
    RubyAPM.config.revision = "abc1234"
    RubyAPM.start!
    @shop = App.create!(name: "Shop", api_key: "nf_test")
  end

  teardown { RubyAPM.reset! }

  # --- driving the app under monitoring -------------------------------------

  def run_request(name)
    app = lambda do |_env|
      RubyAPM.set_transaction_name(name)
      yield
      [200, {}, []]
    end
    RubyAPM::Middleware.new(app).call(Rack::MockRequest.env_for("/orders"))
  end

  def failing_request(name = "Orders#create", message = "card declined")
    assert_raises(OrderFailed) { run_request(name) { raise OrderFailed, message } }
  end

  def raised(message)
    raise OrderFailed, message
  rescue OrderFailed => e
    e
  end

  # --- delivering documents -------------------------------------------------

  # Runs one agent flush and returns the body it tried to POST. +accept+ is
  # what the agent is told about the outcome.
  def agent_flush(accept: true)
    body = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |b| body = b; accept }
    reporter.flush
    refute_nil body, "the agent sent nothing"
    body
  end

  def deliver(body)
    post "/api/v1/ingest", params: body, headers: {
      "Content-Type" => "application/msgpack", "Content-Encoding" => "gzip", "Authorization" => "Bearer nf_test"
    }
    assert_response :accepted
    JSON.parse(response.body)
  end

  def decode(body)
    MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(body)).read)
  end

  def encode(doc)
    ActiveSupport::Gzip.compress(MessagePack.pack(doc))
  end

  # The events inside a document, wherever the agent put them.
  def events_in(node, found = [])
    case node
    when Hash
      if node["id"].to_s.match?(/\A\h{32}\z/) && node.key?("tx")
        found << node
      else
        node.each_value { |v| events_in(v, found) }
      end
    when Array
      node.each { |v| events_in(v, found) }
    end
    found
  end

  # --- reading the database -------------------------------------------------

  def rows
    ActiveRecord::Base.connection.select_all("SELECT * FROM error_events").to_a
  end

  def jsonb_columns
    ActiveRecord::Base.connection.columns("error_events").select { |c| c.sql_type == "jsonb" }.map(&:name)
  end

  # The column holding the whole event.
  def event_of(row)
    values = jsonb_columns.map { |c| row[c].is_a?(String) ? JSON.parse(row[c]) : row[c] }
    event = values.find { |v| v.is_a?(Hash) && v.key?("id") && v.key?("tx") }
    refute_nil event, "no JSONB column of error_events holds the event"
    event
  end

  def epoch(value)
    case value
    when Numeric then value.to_f
    when String then ActiveSupport::TimeZone["UTC"].parse(value).to_f
    else value.to_f
    end
  end

  # --- tests ----------------------------------------------------------------

  test "a request that raises becomes one error_events row holding the whole event" do
    started = Time.now.to_f
    failing_request
    finished = Time.now.to_f
    body = agent_flush
    deliver(body)

    assert_equal 1, rows.size
    row = rows.first
    event = event_of(row)
    sent = events_in(decode(body))
    assert_equal 1, sent.size
    assert_equal sent.first, event.slice(*sent.first.keys), "the whole event is stored"

    assert_match(/\A\h{32}\z/, event["id"])
    assert row.values.any? { |v| v.to_s.delete("-") == event["id"] }, "the event id has its own column: #{row.keys}"
    assert_equal @shop.id, row["app_id"]
    assert_equal ErrorGroup.find_by!(app_id: @shop.id).fingerprint, row["fingerprint"]
    assert_operator epoch(row["ts"]), :>=, started - 1
    assert_operator epoch(row["ts"]), :<=, finished + 1

    assert_equal "Orders#create", event["tx"]
    assert_equal false, event["handled"]
    assert_includes event.to_json, "ErrorEventsAcceptanceTest::OrderFailed"
    assert_includes event.to_json, "card declined"
  end

  test "every occurrence gets its own row while the group and rollup still count them" do
    3.times { failing_request }
    deliver(agent_flush)

    assert_equal 3, rows.size
    assert_equal 3, rows.map { |r| event_of(r)["id"] }.uniq.size
    group = ErrorGroup.find_by!(app_id: @shop.id)
    assert_equal 3, group.total_count
    assert_equal 3, ErrorRollup.where(app_id: @shop.id).sum(:count)
    assert_equal [group.fingerprint], rows.map { |r| r["fingerprint"] }.uniq
  end

  test "capture_exception inside a request stores a handled event" do
    run_request("Orders#update") { RubyAPM.capture_exception(raised("stock mismatch")) }
    deliver(agent_flush)

    assert_equal 1, rows.size
    event = event_of(rows.first)
    assert_equal true, event["handled"]
    assert_equal "Orders#update", event["tx"]
  end

  test "capture_exception outside any transaction stores an unattributed event" do
    RubyAPM.capture_exception(raised("in a thread"))
    deliver(agent_flush)

    assert_equal 1, rows.size
    event = event_of(rows.first)
    assert_equal "Background/unattributed", event["tx"]
    assert_equal true, event["handled"]
    assert_equal ErrorGroup.find_by!(app_id: @shop.id).fingerprint, rows.first["fingerprint"]
  end

  test "ingesting the same document twice stores each event once" do
    failing_request("Orders#create", "first")
    failing_request("Orders#create", "second")
    body = agent_flush
    deliver(body)
    deliver(body)

    assert_equal 2, rows.size
    assert_equal 2, ErrorGroup.where(app_id: @shop.id).sum(:total_count)
  end

  test "an event delivered again in a new bucket is still stored once" do
    failing_request
    doc = decode(agent_flush)
    deliver(encode(doc))
    # Without bucket ids the server cannot skip the bucket, so only the
    # events' own unique key can stop a second copy.
    doc["buckets"].each { |b| b.delete("id") }
    deliver(encode(doc))

    assert_equal 1, rows.size
  end

  test "events from a failed POST are re-sent and stored" do
    failing_request("Orders#create", "first")
    agent_flush(accept: false) # the server never got it
    failing_request("Orders#create", "second")
    deliver(agent_flush)

    assert_equal 2, rows.size
    messages = rows.map { |r| event_of(r).to_json }
    assert messages.any? { |m| m.include?("first") }
    assert messages.any? { |m| m.include?("second") }
  end

  test "a retry after the server had already committed stores each event once" do
    failing_request("Orders#create", "first")
    deliver(agent_flush(accept: false)) # stored, but the agent saw a failure
    failing_request("Orders#create", "second")
    deliver(agent_flush)

    assert_equal 2, rows.size
    assert_equal 2, rows.map { |r| event_of(r)["id"] }.uniq.size
  end

  test "a document from an older agent, without events, ingests as before" do
    ts = (Time.now.to_i / 60) * 60
    doc = {
      "v" => 1, "agent" => "0.2.3", "app" => "Shop", "host" => "web-1", "pid" => 42,
      "buckets" => [{
        "id" => SecureRandom.uuid, "ts" => ts,
        "transactions" => [{ "type" => "web", "name" => "Orders#create", "count" => 2, "total" => 30.0, "min" => 10.0,
                             "max" => 20.0, "sumsq" => 500.0, "errors" => 2, "apdex" => [0, 0, 2], "hist" => { "12" => 2 } }],
        "sql" => [],
        "errors" => [{ "tx_type" => "web", "tx" => "Orders#create", "class" => "PaymentFailed", "message" => "card declined",
                       "backtrace" => ["app/services/pay.rb:3"], "count" => 2, "uri" => "/orders", "last_at" => ts + 5 }]
      }]
    }
    result = deliver(encode(doc))

    assert_equal({ "tx_rollups" => 1, "app_rollups" => 1, "error_groups" => 1, "error_rollups" => 1 },
                 result["rows"].except("error_events"))
    assert_equal 0, result["rows"].fetch("error_events", 0)
    group = ErrorGroup.find_by!(app_id: @shop.id)
    assert_equal ["PaymentFailed", "card declined", 2, "Orders#create", "/orders", false],
                 [group.error_class, group.message, group.total_count, group.last_tx_name, group.last_uri, group.handled]
    assert_equal ["app/services/pay.rb:3"], group.backtrace
    assert_equal 2, ErrorRollup.find_by!(app_id: @shop.id).count
    assert_equal 2, TxRollup.find_by!(app_id: @shop.id).count
    assert_empty rows, "no events are made up for an older agent"
  end
end

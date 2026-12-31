require "test_helper"
require "ruby_apm"

# Acceptance: the event page links to the trace of the same request, found by
# transaction_id.
class ErrorEventTraceLinkTest < ActionDispatch::IntegrationTest
  class OrderFailed < StandardError; end

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_test")
    @other = App.create!(name: "Blog", api_key: "nf_blog")
    @at = Time.now.to_f - 600
    sign_in
  end

  teardown { RubyAPM.reset! }

  # --- storing --------------------------------------------------------------

  test "the transaction_id of a trace is stored" do
    first, second = new_id, new_id
    ingest(traces: [ trace(first, uri: "/first"), trace(second, uri: "/second") ])

    stored = Trace.where(app_id: @shop.id).to_h { |t| [ t.uri, t.attributes.fetch("transaction_id") ] }
    assert_equal({ "/first" => first, "/second" => second }, stored)
  end

  # --- the link -------------------------------------------------------------

  test "the event page links to the trace with the same transaction_id and no other" do
    mine, theirs = new_id, new_id
    event = event(mine)
    # Same class and transaction name, so only the id tells them apart.
    ingest(events: [ event ], traces: [ trace(mine), trace(theirs, at: @at + 1) ])

    assert_equal [ trace_path(mine) ], trace_links(event)
  end

  test "each event links to its own request's trace" do
    ids = [ new_id, new_id, new_id ]
    events = ids.each_with_index.map { |id, i| event(id, at: @at + i) }
    ingest(events: events, traces: ids.each_with_index.map { |id, i| trace(id, at: @at + i) })

    ids.zip(events).each { |id, e| assert_equal [ trace_path(id) ], trace_links(e) }
  end

  test "all events of one request link to its trace" do
    id = new_id
    events = [ event(id), event(id, handled: true) ]
    ingest(events: events, traces: [ trace(id) ])

    events.each { |e| assert_equal [ trace_path(id) ], trace_links(e) }
  end

  test "a handled error links to its request's trace although the trace has no error" do
    id = new_id
    event = event(id, handled: true)
    ingest(events: [ event ], traces: [ trace(id, error: nil, status: 200) ])

    assert_equal [ trace_path(id) ], trace_links(event)
  end

  test "a trace that arrives in a later document is linked once stored" do
    id = new_id
    event = event(id)
    ingest(events: [ event ])
    assert_empty trace_links(event)

    ingest(traces: [ trace(id) ])

    assert_equal [ trace_path(id) ], trace_links(event)
  end

  test "an older event still links to its stored trace" do
    id = new_id
    at = Time.now.to_f - 3 * 86_400
    event = event(id, at: at)
    ingest(events: [ event ], traces: [ trace(id, at: at) ])

    assert_equal [ trace_path(id) ], trace_links(event)
  end

  # --- no matching trace ----------------------------------------------------

  test "an event whose trace was not stored has no trace link" do
    stored, missing = new_id, new_id
    linked = event(stored)
    unlinked = event(missing, at: @at + 1)
    ingest(events: [ linked, unlinked ], traces: [ trace(stored) ])

    assert_equal [ trace_path(stored) ], trace_links(linked)
    assert_empty trace_links(unlinked)
  end

  test "an event without a transaction_id is not linked to a trace without one" do
    id = new_id
    linked = event(id)
    unlinked = event(nil, at: @at + 1)
    ingest(events: [ linked, unlinked ], traces: [ trace(id), trace(nil, at: @at + 1) ])

    assert_equal [ trace_path(id) ], trace_links(linked)
    assert_empty trace_links(unlinked)
  end

  test "a trace of another app with the same transaction_id is not linked" do
    foreign, own = new_id, new_id
    unlinked = event(foreign)
    linked = event(own, at: @at + 1)
    ingest(traces: [ trace(foreign) ], app: @other)
    ingest(events: [ unlinked, linked ], traces: [ trace(own) ])

    assert_equal [ trace_path(own) ], trace_links(linked)
    assert_empty trace_links(unlinked)
  end

  test "the link goes away with the trace" do
    id = new_id
    event = event(id)
    ingest(events: [ event ], traces: [ trace(id) ])
    assert_equal [ trace_path(id) ], trace_links(event)

    Trace.where(app_id: @shop.id).delete_all

    assert_empty trace_links(event)
  end

  test "an errored trace kept by thinning stays linked" do
    id = new_id
    at = (Time.now - 2.days).beginning_of_hour.to_f
    event = event(id, at: at)
    slower = (1..Maintenance::TRACES_PER_HOUR + 2).map { trace(new_id, at: at, duration: 5_000.0, error: nil, status: 200) }
    ingest(events: [ event ], traces: [ trace(id, at: at, duration: 1.0), *slower ])

    Maintenance.thin_traces(1.day.ago)

    assert_equal [ trace_path(id) ], trace_links(event)
  end

  # --- older agents ---------------------------------------------------------

  test "traces and events from an older agent ingest as before" do
    old_event = event(nil)
    result = ingest(events: [ old_event ], traces: [ trace(nil, uri: "/old", duration: 812.5) ], agent: "0.2.7")

    assert_equal 1, result["rows"]["traces"]
    stored = Trace.find_by!(app_id: @shop.id)
    assert_nil stored.attributes.fetch("transaction_id")
    assert_equal [ "web", "Orders#create", "/old", 812.5, 500, "OrderFailed", 1, "web-1" ],
                 [ stored.tx_type, stored.tx_name, stored.uri, stored.duration, stored.status, stored.error_class,
                   stored.segment_count, stored.hostname ]
    assert_empty trace_links(old_event)
  end

  # --- with the real agent --------------------------------------------------

  test "an error recorded by the agent links to the trace of its request" do
    start_agent
    failing_request("Orders#create")
    failing_request("Refunds#create")
    agent_flush

    assert_equal 2, Trace.where(app_id: @shop.id).count
    events = ErrorEvent.where(app_id: @shop.id).to_a
    assert_equal 2, events.size
    events.each do |e|
      trace = Trace.find_by!(app_id: @shop.id, tx_name: e.data["tx"])
      assert_match(/\A\h{32}\z/, trace.attributes.fetch("transaction_id").to_s)
      assert_equal trace.transaction_id, e.data["transaction_id"]
      assert_equal [ app_trace_path(@shop, trace) ], trace_links(e)
    end
  end

  test "of two like failures in one flush only the one whose trace was sent is linked" do
    start_agent
    2.times { failing_request("Orders#create") }
    agent_flush

    stored = Trace.where(app_id: @shop.id).to_a
    assert_equal 1, stored.size, "the agent ships no more traces than before"
    links = ErrorEvent.where(app_id: @shop.id).map { |e| trace_links(e) }
    assert_equal [ [], [ app_trace_path(@shop, stored.first) ] ], links.sort_by(&:size)
  end

  test "an unattributed error from the agent has no trace link" do
    start_agent
    failing_request("Orders#create")
    RubyAPM.capture_exception(OrderFailed.new("in a thread"))
    agent_flush

    events = ErrorEvent.where(app_id: @shop.id).to_a.index_by { |e| e.data["tx"] }
    assert_equal 1, trace_links(events.fetch("Orders#create")).size
    assert_empty trace_links(events.fetch("Background/unattributed"))
  end

  private

  def new_id = SecureRandom.hex(16)

  # An event as an agent sends it; a nil id is left out, as older agents do.
  def event(transaction_id, at: @at, handled: false)
    { "id" => new_id, "ts" => at, "tx_type" => "web", "tx" => "Orders#create", "class" => "OrderFailed",
      "message" => "card declined", "backtrace" => [ "app/models/order.rb:12:in `pay'" ], "handled" => handled,
      "uri" => "/orders", "transaction_id" => transaction_id }.compact
  end

  def trace(transaction_id, at: @at, uri: "/orders", duration: 120.0, error: "OrderFailed", status: 500)
    { "tx_type" => "web", "tx" => "Orders#create", "ts" => at, "duration" => duration, "uri" => uri, "status" => status,
      "error" => error, "segments" => 1, "breakdown" => {}, "attributes" => {},
      "tree" => [ "Middleware/Rack", "middleware", 0.0, duration, [] ], "transaction_id" => transaction_id }.compact
  end

  def ingest(events: [], traces: [], app: @shop, agent: "0.3.0")
    buckets = events.group_by { |e| e["ts"].to_i / 60 * 60 }.map do |ts, list|
      errors = list.map { |e| e.slice("tx_type", "tx", "class", "message", "backtrace", "handled", "uri").merge("count" => 1, "last_at" => e["ts"]) }
      { "ts" => ts, "errors" => errors, "events" => list }
    end
    document = { "v" => 1, "agent" => agent, "app" => app.name, "host" => "web-1", "pid" => 1,
                 "sent_at" => Time.now.to_f, "buckets" => buckets, "traces" => traces }
    post "/api/v1/ingest", params: document.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
    JSON.parse(response.body)
  end

  def trace_path(transaction_id)
    app_trace_path(@shop, Trace.find_by!(app_id: @shop.id, transaction_id: transaction_id))
  end

  # The paths of the single traces that the event's page links to. +event+ is
  # a stored ErrorEvent or the hash that was ingested.
  def trace_links(event)
    record = event.is_a?(ErrorEvent) ? event : ErrorEvent.find_by!(app_id: @shop.id, event_id: event["id"])
    get "/apps/#{@shop.to_param}/errors/#{record.fingerprint}/events/#{record.event_id}"
    assert_response :success
    css_select("a[href]").map { |a| URI.parse(a["href"]).path }.grep(%r{\A/apps/[^/]+/traces/[^/]+\z}).uniq
  end

  # --- driving the real agent -----------------------------------------------

  def start_agent
    RubyAPM.reset!
    RubyAPM.config.enabled = true
    RubyAPM.config.api_key = "nf_test"
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.endpoint = "http://127.0.0.1:1" # nothing leaves the test
    RubyAPM.config.flush_interval = 3_600          # only the test flushes
    RubyAPM.config.revision = "abc1234"
    RubyAPM.start!
  end

  def failing_request(name)
    app = lambda do |_env|
      RubyAPM.set_transaction_name(name)
      raise OrderFailed, "card declined"
    end
    assert_raises(OrderFailed) { RubyAPM::Middleware.new(app).call(Rack::MockRequest.env_for("/orders")) }
  end

  def agent_flush
    body = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |b| body = b; true }
    reporter.flush
    refute_nil body, "the agent sent nothing"
    post "/api/v1/ingest", params: body, headers: {
      "Content-Type" => "application/msgpack", "Content-Encoding" => "gzip", "Authorization" => "Bearer nf_test"
    }
    assert_response :accepted
  end
end

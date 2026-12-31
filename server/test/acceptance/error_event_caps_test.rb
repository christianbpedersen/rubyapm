require "test_helper"
require "ruby_apm"

# The server stores at most 100 events per error group per hour and counts
# every occurrence; old events are deleted by maintenance.
class ErrorEventCapsAcceptanceTest < ActionDispatch::IntegrationTest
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

  # --- documents built by hand, as an agent that does not cap would send ------

  def event(klass, at)
    { "id" => SecureRandom.hex(16), "ts" => at.to_f, "tx_type" => "web", "tx" => "Orders#create", "class" => klass,
      "message" => "boom", "backtrace" => ["app/models/order.rb:1"], "handled" => false, "uri" => "/orders" }
  end

  # +occurrences+ is { class name => how many }, each occurrence with an event.
  def ingest(occurrences, at: Time.current, key: "nf_test")
    errors = occurrences.map do |klass, n|
      event(klass, at).slice("tx_type", "tx", "class", "message", "backtrace", "uri", "handled")
                      .merge("count" => n, "last_at" => at.to_f)
    end
    events = occurrences.flat_map { |klass, n| Array.new(n) { event(klass, at) } }
    doc = { "v" => 1, "agent" => "0.2.4", "app" => "Shop", "host" => "web-1", "pid" => 1,
            "buckets" => [{ "id" => SecureRandom.uuid, "ts" => at.to_i / 60 * 60, "errors" => errors, "events" => events }] }
    post "/api/v1/ingest", params: doc.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{key}" }
    assert_response :accepted
  end

  # --- reading ----------------------------------------------------------------

  def group(klass, app = @shop) = ErrorGroup.find_by!(app_id: app.id, error_class: klass)

  def stored(klass, app = @shop)
    ErrorEvent.where(app_id: app.id, fingerprint: group(klass, app).fingerprint).count
  end

  def rolled_up(klass)
    ErrorRollup.where(app_id: @shop.id, fingerprint: group(klass).fingerprint).sum(:count)
  end

  # The Count cell of the group's row on the errors list.
  def listed_count(klass)
    get "/apps/#{@shop.id}/errors", params: { range: "3h" }
    assert_response :success
    link = "a[href*='/errors/#{group(klass).fingerprint}']"
    row = css_select("table tbody tr").find { |tr| tr.css(link).any? }
    refute_nil row, "#{klass} is not on the errors list"
    row.css("td.num").first.text.strip
  end

  # --- the server's cap -------------------------------------------------------

  test "one document with 150 events for a group stores 100" do
    sign_in
    ingest({ "Boom" => 150 })

    assert_equal 100, stored("Boom")
    assert_equal 150, group("Boom").total_count
    assert_equal 150, rolled_up("Boom")
    assert_equal "150", listed_count("Boom")
  end

  test "the cap holds across documents in the same hour" do
    travel_to 1.day.ago.beginning_of_hour + 10.minutes
    ingest({ "Boom" => 60 })
    travel 5.minutes
    ingest({ "Boom" => 60 })
    travel 5.minutes
    ingest({ "Boom" => 60 })

    assert_equal 100, stored("Boom")
    assert_equal 180, group("Boom").total_count
    assert_equal 180, rolled_up("Boom")
  end

  test "each error group has its own cap" do
    ingest({ "Boom" => 130, "Bang" => 120, "Fizz" => 7 })

    assert_equal [100, 100, 7], %w[Boom Bang Fizz].map { |k| stored(k) }
    assert_equal [130, 120, 7], %w[Boom Bang Fizz].map { |k| group(k).total_count }
  end

  test "each app has its own cap" do
    other = App.create!(name: "Blog", api_key: "nf_blog")
    ingest({ "Boom" => 120 })
    ingest({ "Boom" => 120 }, key: "nf_blog")

    assert_equal 100, stored("Boom")
    assert_equal 100, stored("Boom", other)
  end

  test "a later hour stores events again" do
    start = 1.day.ago.beginning_of_hour + 30.minutes
    travel_to start
    ingest({ "Boom" => 150 })
    travel_to start + 3.hours
    ingest({ "Boom" => 150 })

    assert_equal 200, stored("Boom")
    assert_equal 300, group("Boom").total_count
  end

  # --- agent and server together ----------------------------------------------

  def occur(times)
    app = lambda do |_env|
      RubyAPM.set_transaction_name("Orders#create")
      raise OrderFailed, "card declined"
    end
    times.times do
      assert_raises(OrderFailed) { RubyAPM::Middleware.new(app).call(Rack::MockRequest.env_for("/orders")) }
    end
  end

  def flush_agent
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

  test "the errors list counts every occurrence of a noisy error although few events are shipped" do
    sign_in
    occur(1_200)
    flush_agent

    klass = "ErrorEventCapsAcceptanceTest::OrderFailed"
    assert_equal 10, stored(klass)
    assert_equal 1_200, group(klass).total_count
    assert_equal "1,200", listed_count(klass)
  end

  test "many flushes in an hour store 100 events and count every occurrence" do
    sign_in
    travel_to 10.minutes.ago.beginning_of_hour + 1.minute
    12.times do
      occur(15)
      flush_agent
      travel 10.seconds
    end
    travel_back

    klass = "ErrorEventCapsAcceptanceTest::OrderFailed"
    assert_equal 100, stored(klass)
    assert_equal 180, group(klass).total_count
    assert_equal "180", listed_count(klass)
  end

  # --- retention --------------------------------------------------------------

  test "maintenance deletes events older than RETENTION_DAYS, like the rollups" do
    days = Maintenance::RETENTION_DAYS
    ingest({ "Ancient" => 2 }, at: (days + 1).days.ago)
    ingest({ "Recent" => 3 }, at: (days - 1).days.ago)
    ingest({ "Fresh" => 1 })
    assert_equal 6, ErrorEvent.where(app_id: @shop.id).count

    Maintenance.run

    assert_equal [0, 3, 1], %w[Ancient Recent Fresh].map { |k| stored(k) }
    assert_equal [0, 3, 1], %w[Ancient Recent Fresh].map { |k| rolled_up(k) }
  end
end

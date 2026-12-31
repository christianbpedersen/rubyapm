require "test_helper"
require "ruby_apm"

# Sampled error events: the server's counts stay those of every occurrence, and
# the group page says when the events it received were sampled.
#
# The group page shows backtraces, which name this file and class: neither may
# contain the word the page assertions look for.
class ErrorEventRateAcceptanceTest < ActionDispatch::IntegrationTest
  class OrderFailed < StandardError; end

  CLASS_NAME = "ErrorEventRateAcceptanceTest::OrderFailed"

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

  # --- documents built by hand ------------------------------------------------

  # One occurrence of +klass+ per entry of +rates+, each with an event carrying
  # that sample_rate. A nil rate is an agent that sends no sample_rate.
  def ingest(klass, rates)
    at = Time.current
    row = { "tx_type" => "web", "tx" => "Orders#create", "class" => klass, "message" => "boom",
            "backtrace" => ["app/models/order.rb:1"], "handled" => false, "uri" => "/orders" }
    events = rates.map do |rate|
      row.merge("id" => SecureRandom.hex(16), "ts" => at.to_f, "sample_rate" => rate).compact
    end
    doc = { "v" => 1, "agent" => "0.2.7", "app" => "Shop", "host" => "web-1", "pid" => 1,
            "buckets" => [{ "id" => SecureRandom.uuid, "ts" => at.to_i / 60 * 60,
                            "errors" => [row.merge("count" => rates.size, "last_at" => at.to_f)],
                            "events" => events }] }
    post "/api/v1/ingest", params: doc.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer nf_test" }
    assert_response :accepted
  end

  # --- reading ----------------------------------------------------------------

  def group(klass) = ErrorGroup.find_by!(app_id: @shop.id, error_class: klass)

  def stored(klass) = ErrorEvent.where(app_id: @shop.id, fingerprint: group(klass).fingerprint)

  def rolled_up(klass)
    ErrorRollup.where(app_id: @shop.id, fingerprint: group(klass).fingerprint).sum(:count)
  end

  # The words of the group page, without its backtrace.
  def page_text(klass)
    get "/apps/#{@shop.id}/errors/#{group(klass).fingerprint}"
    assert_response :success
    main = css_select("main").first
    main.css("pre, script").remove
    main.text + main.css("[title]").map { |n| n["title"] }.join(" ")
  end

  # --- counts -----------------------------------------------------------------

  test "with a rate of 0.0 no events are stored and the group counts every occurrence" do
    occur(3)
    flush_agent
    assert_equal 3, group(CLASS_NAME).total_count
    assert_equal 3, stored(CLASS_NAME).count

    RubyAPM.config.error_sample_rate = 0.0
    occur(25)
    flush_agent

    assert_equal 28, group(CLASS_NAME).total_count
    assert_equal 28, rolled_up(CLASS_NAME)
    assert_equal 3, stored(CLASS_NAME).count, "no event was shipped at 0.0"
  end

  test "with a rate of 0.5 the stored events carry it and the group counts every occurrence" do
    RubyAPM.config.error_sample_rate = 0.5
    previous = srand(12_345)
    begin
      20.times do
        occur(10)
        flush_agent
      end
    ensure
      srand(previous)
    end

    assert_equal 200, group(CLASS_NAME).total_count
    assert_equal 200, rolled_up(CLASS_NAME)
    # About half of 200; the server stores at most 100 per group per hour.
    assert_includes 60..100, stored(CLASS_NAME).count
    assert_equal [0.5], stored(CLASS_NAME).map { |e| e.data["sample_rate"] }.uniq

    sign_in
    assert_match(/sampl/i, page_text(CLASS_NAME))
  end

  # --- the group page ---------------------------------------------------------

  test "the group page says when events were sampled, and only then" do
    sign_in
    ingest("Sometimes", [0.25, 0.25])
    ingest("Always", [1.0, 1.0])
    ingest("OldAgent", [nil, nil])

    assert_match(/sampl/i, page_text("Sometimes"))
    assert_no_match(/sampl/i, page_text("Always"))
    assert_no_match(/sampl/i, page_text("OldAgent"))
  end
end

require "test_helper"
require "ruby_apm"

# End to end: the agent's config.before_send drops or changes events, its
# document goes through the ingest API, and the database shows the result.
class BeforeSendAcceptanceTest < ActionDispatch::IntegrationTest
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

  def failing_request(message = "card declined")
    app = lambda do |_env|
      RubyAPM.set_transaction_name("Orders#create")
      raise OrderFailed, message
    end
    assert_raises(OrderFailed) { RubyAPM::Middleware.new(app).call(Rack::MockRequest.env_for("/orders")) }
  end

  # Runs one agent flush and posts what it sent to the ingest API.
  def deliver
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

  def group = ErrorGroup.where(app_id: @shop.id).sole

  def events = ErrorEvent.where(app_id: @shop.id)

  def rollup_count = ErrorRollup.where(app_id: @shop.id).sum(:count)

  test "dropped events still count in the group's occurrences" do
    RubyAPM.config.before_send = ->(_event, _exception) { nil }
    3.times { failing_request }
    deliver

    assert_equal 0, events.count
    assert_equal 3, group.total_count
    assert_equal 3, rollup_count
  end

  test "occurrences dropped in a later flush add to an existing group" do
    drop = false
    RubyAPM.config.before_send = ->(event, _exception) { drop ? nil : event }
    failing_request
    deliver
    drop = true
    2.times { failing_request }
    deliver

    assert_equal 1, events.count
    assert_equal 3, group.total_count
    assert_equal 3, rollup_count
  end

  test "a changed event is stored as returned, under the group that counted it" do
    RubyAPM.config.before_send = lambda do |event, _exception|
      event.merge("message" => event["message"].gsub("hunter2", "[scrubbed]"))
    end
    failing_request("password hunter2 rejected")
    deliver

    assert_equal "password [scrubbed] rejected", events.sole.data["message"]
    assert_equal "password [scrubbed] rejected", group.message
    assert_equal group.fingerprint, events.sole.fingerprint
    assert_equal 1, group.total_count
    refute_includes [events.sole.attributes, group.attributes].to_json, "hunter2"
  end
end

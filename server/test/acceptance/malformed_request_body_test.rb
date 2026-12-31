require "test_helper"
require "ruby_apm"

# Acceptance: a client sending a malformed request body is not an application
# error. Real requests go through the Rails middleware stack with the agent on,
# and what the agent sends is delivered to the ingest API.
class MalformedRequestBodyAcceptanceTest < ActionDispatch::IntegrationTest
  PARSE_ERROR = "ActionDispatch::Http::Parameters::ParseError"

  class OrdersController < ActionController::Base
    def create
      params[:order]
      head :created
    end

    # The app's own parsing of something that is not the request body.
    def import
      JSON.parse("{bad")
      head :created
    end
  end

  TX = "#{OrdersController.name}#create"
  IMPORT_TX = "#{OrdersController.name}#import"

  DETAILED = "action_dispatch.show_detailed_exceptions"

  setup do
    # Answer as production does. The development error page re-reads the
    # parameters and would itself fail on a malformed body.
    @detailed = Rails.application.env_config[DETAILED]
    Rails.application.env_config[DETAILED] = false
    RubyAPM.reset!
    RubyAPM.config.enabled = true
    RubyAPM.config.api_key = "nf_test"
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.endpoint = "http://127.0.0.1:1" # nothing leaves the test
    RubyAPM.config.flush_interval = 3_600          # only the test flushes
    RubyAPM.config.revision = "abc1234"
    RubyAPM.config.apdex_t = 60_000.0              # only an error can frustrate
    RubyAPM.start!
    RubyAPM.aggregator.drain
    @shop = App.create!(name: "Shop", api_key: "nf_test")
  end

  teardown do
    Rails.application.env_config[DETAILED] = @detailed
    RubyAPM.reset!
  end

  def with_orders_routes
    with_routing do |set|
      set.draw do
        post "/orders" => "malformed_request_body_acceptance_test/orders#create"
        post "/orders/import" => "malformed_request_body_acceptance_test/orders#import"
        post "/api/v1/ingest" => "api/v1/ingest#create"
      end
      yield
    end
  end

  def post_json(path, body)
    post path, params: body, headers: { "Content-Type" => "application/json" }
  end

  # Flushes the agent, delivers what it sent to the server, returns the document.
  def flush_to_server
    body = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |b| body = b; true }
    reporter.flush
    refute_nil body, "the agent sent nothing"

    post "/api/v1/ingest", params: body, headers: {
      "Content-Type" => "application/msgpack", "Content-Encoding" => "gzip", "Authorization" => "Bearer nf_test"
    }
    assert_response :accepted
    MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(body)).read)
  end

  def transaction_row(doc, name)
    rows = doc["buckets"].flat_map { |b| b["transactions"] }.select { |t| t["name"] == name }
    refute_empty rows, "no transaction #{name} was sent"
    { count: rows.sum { |r| r["count"] }, errors: rows.sum { |r| r["errors"] },
      apdex: rows.map { |r| r["apdex"] }.transpose.map(&:sum) }
  end

  def error_classes(doc)
    doc["buckets"].flat_map { |b| Array(b["errors"]) }.map { |e| e["class"] }
  end

  test "a malformed JSON body returns 400 and produces no error entry" do
    with_orders_routes do
      post_json "/orders", "{bad"
      assert_response :bad_request

      doc = flush_to_server
      assert_empty error_classes(doc)
      assert_equal 0, ErrorGroup.where(app_id: @shop.id).count
      assert_equal 0, ErrorEvent.count
    end
  end

  test "a malformed JSON body is not a transaction error and is not scored frustrated" do
    with_orders_routes do
      post_json "/orders", "{bad"
      assert_response :bad_request

      row = transaction_row(flush_to_server, TX)
      assert_equal 1, row[:count], "the request is still measured"
      assert_equal 0, row[:errors]
      assert_equal [1, 0, 0], row[:apdex], "[satisfied, tolerating, frustrated]"
    end
  end

  test "a JSON::ParserError raised by the app's own code is still recorded" do
    with_orders_routes do
      post_json "/orders", "{bad"
      assert_response :bad_request
      assert_raises(JSON::ParserError) { post_json "/orders/import", '{"order":1}' }

      doc = flush_to_server
      assert_equal ["JSON::ParserError"], error_classes(doc)
      assert_equal ["JSON::ParserError"], ErrorGroup.where(app_id: @shop.id).pluck(:error_class)
      row = transaction_row(doc, IMPORT_TX)
      assert_equal 1, row[:errors]
      assert_equal [0, 0, 1], row[:apdex]
    end
  end

  test "an app that removes the class from ignored_errors records it again" do
    assert RubyAPM.config.ignored_errors.delete(PARSE_ERROR), "#{PARSE_ERROR} is not ignored by default"

    with_orders_routes do
      post_json "/orders", "{bad"
      assert_response :bad_request

      doc = flush_to_server
      assert_equal [PARSE_ERROR], error_classes(doc)
      assert_equal [PARSE_ERROR], ErrorGroup.where(app_id: @shop.id).pluck(:error_class)
      assert_equal 1, transaction_row(doc, TX)[:errors]
    end
  end
end

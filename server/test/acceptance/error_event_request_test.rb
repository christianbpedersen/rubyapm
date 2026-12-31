require "test_helper"
require "ruby_apm"

# End to end: the real agent, inside this Rails app, records a failing request;
# its document goes through the ingest API and the event page shows the request.
class ErrorEventRequestAcceptanceTest < ActionDispatch::IntegrationTest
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

  # A request as Rails hands it to the middleware stack: the app's env_config
  # (with its filter_parameters) is merged in, and ActionDispatch::RequestId
  # runs inside the agent's middleware.
  def failing_request(url, env = {})
    app = lambda do |_env|
      RubyAPM.set_transaction_name("Orders#create")
      raise OrderFailed, "card declined"
    end
    stack = RubyAPM::Middleware.new(ActionDispatch::RequestId.new(app, header: "X-Request-Id"))
    env = Rails.application.env_config.merge(Rack::MockRequest.env_for(url, env))
    assert_raises(OrderFailed) { stack.call(env) }
  end

  def browser_env
    {
      method: "POST", input: "a=1",
      "HTTP_HOST" => "shop.example.com", "CONTENT_TYPE" => "application/x-www-form-urlencoded", "CONTENT_LENGTH" => "3",
      "HTTP_USER_AGENT" => "AcceptanceBrowser/9.1", "HTTP_REFERER" => "https://shop.example.com/cart",
      "HTTP_ACCEPT" => "text/html;q=0.8", "HTTP_ACCEPT_LANGUAGE" => "da-DK",
      "HTTP_X_REQUEST_ID" => "req-acceptance-5521",
      "HTTP_AUTHORIZATION" => "Bearer authorization-secret", "HTTP_COOKIE" => "session=cookie-secret"
    }
  end

  # --- delivering documents -------------------------------------------------

  def agent_flush
    body = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |b| body = b; true }
    reporter.flush
    refute_nil body, "the agent sent nothing"
    body
  end

  def deliver(body)
    post "/api/v1/ingest", params: body, headers: {
      "Content-Type" => "application/msgpack", "Content-Encoding" => "gzip", "Authorization" => "Bearer nf_test"
    }
    assert_response :accepted
  end

  def visit_event(event)
    sign_in
    get "/apps/#{@shop.to_param}/errors/#{event.fingerprint}/events/#{event.event_id}"
    assert_response :success
  end

  def page_text
    Nokogiri::HTML5(response.body).at("body").xpath(".//text()[not(ancestor::script) and not(ancestor::style)]")
            .map(&:text).join(" ").squish
  end

  # --- tests ----------------------------------------------------------------

  test "the stored event holds the request, filtered by the app's filter_parameters" do
    # :email and /\Acode\z/ are in this app's filter_parameters but not in the
    # agent's list for apps without Rails; "author" would match that list's
    # "auth" but nothing of the app's.
    failing_request("https://shop.example.com/orders?email=ann%40example.org&code=oauth-code-secret" \
                    "&token=token-secret&author=tolkien&page=2", browser_env)
    body = agent_flush
    deliver(body)

    data = ErrorEvent.where(app_id: @shop.id).sole.data
    request = data["request"]
    assert_kind_of Hash, request, "a web event carries `request`"
    assert_equal "POST", request["method"]
    assert_equal "https://shop.example.com/orders", request["url"]
    assert_equal "req-acceptance-5521", request["request_id"]
    query = request["query"]
    query = Rack::Utils.parse_nested_query(query) if query.is_a?(String)
    assert_equal({ "email" => "[FILTERED]", "code" => "[FILTERED]", "token" => "[FILTERED]",
                   "author" => "tolkien", "page" => "2" }, query)
    assert_equal "AcceptanceBrowser/9.1", request.dig("headers", "User-Agent")
    assert_equal "shop.example.com", request.dig("headers", "Host")

    sent = ActiveSupport::Gzip.decompress(body).b
    [ "ann@example.org", "ann%40example.org", "oauth-code-secret", "token-secret",
      "authorization-secret", "cookie-secret" ].each do |secret|
      refute_includes sent, secret
    end
  end

  test "the event page shows the request" do
    failing_request("https://shop.example.com/orders?sort=newest-first&token=token-secret", browser_env)
    deliver(agent_flush)
    visit_event(ErrorEvent.where(app_id: @shop.id).sole)

    text = page_text
    [ "POST", "https://shop.example.com/orders", "sort", "newest-first", "token", "[FILTERED]", "req-acceptance-5521",
      "User-Agent", "AcceptanceBrowser/9.1", "Referer", "https://shop.example.com/cart", "Accept", "text/html;q=0.8",
      "Accept-Language", "da-DK", "Content-Type", "application/x-www-form-urlencoded", "Content-Length",
      "Host" ].each do |value|
      assert_includes text, value
    end
    refute_includes response.body, "token-secret"
    refute_includes response.body, "authorization-secret"
    refute_includes response.body, "cookie-secret"
  end

  test "job and unattributed event pages have no request section" do
    failing_request("https://shop.example.com/orders", browser_env)
    assert_raises(OrderFailed) { RubyAPM.in_transaction("ReceiptJob") { raise OrderFailed, "job failed" } }
    begin
      raise OrderFailed, "in a thread"
    rescue OrderFailed => e
      RubyAPM.capture_exception(e)
    end
    deliver(agent_flush)
    events = ErrorEvent.where(app_id: @shop.id).index_by { |ev| ev.data["tx"] }

    visit_event(events.fetch("Orders#create"))
    assert_includes page_text, "AcceptanceBrowser/9.1"

    [ "ReceiptJob", "Background/unattributed" ].each do |tx|
      assert_nil events.fetch(tx).data["request"]
      visit_event(events.fetch(tx))
      assert_select "h1, h2, h3, h4, dt, summary, caption", { text: /\A\s*Request\b/i, count: 0 }
      [ "User-Agent", "AcceptanceBrowser/9.1", "req-acceptance-5521", "shop.example.com" ].each do |value|
        refute_includes page_text, value, "#{tx} has no request"
      end
    end
  end

  test "HTML in request values is escaped on the event page" do
    at = Time.now.to_f
    error = { "tx_type" => "web", "tx" => "Orders#create", "class" => "PaymentFailed", "message" => "card declined",
              "backtrace" => [ "app/models/payment.rb:12" ], "handled" => false, "uri" => "/orders" }
    request = {
      "method" => "GET", "url" => "http://shop.example.com/<x-url>", "query" => { "<x-name>" => "<x-value>" },
      "headers" => { "User-Agent" => "<x-agent>" }, "request_id" => "<x-id>"
    }
    event = error.merge("id" => SecureRandom.hex(16), "ts" => at, "request" => request)
    document = {
      "v" => 1, "app" => "Shop", "host" => "web-1", "pid" => 1, "sent_at" => at,
      "buckets" => [ { "ts" => at.to_i / 60 * 60, "errors" => [ error.merge("count" => 1, "last_at" => at) ],
                       "events" => [ event ] } ]
    }
    post "/api/v1/ingest", params: document.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer nf_test" }
    assert_response :accepted
    visit_event(ErrorEvent.where(app_id: @shop.id).sole)

    %w[<x-url> <x-name> <x-value> <x-agent> <x-id>].each { |value| assert_includes page_text, value }
    assert_select "x-url, x-name, x-value, x-agent, x-id", 0
  end
end

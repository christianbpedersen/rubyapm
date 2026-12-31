require "test_helper"
require "ruby_apm"

# The event page lists the breadcrumbs that led to the error.
class ErrorBreadcrumbsPageTest < ActionDispatch::IntegrationTest
  class OrderFailed < StandardError; end

  TIME_BEFORE = ->(seconds) { /[-−]#{Regexp.escape(seconds)}\s?s\b/ }

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_test")
    # A whole second some minutes ago, so offsets from it are exact.
    @at = (Time.now.to_i / 60 - 20) * 60 + 7
    sign_in
  end

  teardown { RubyAPM.reset! }

  # --- helpers ---------------------------------------------------------------

  def crumb(message, before:, category: "payment", level: "info", data: nil)
    { "ts" => (@at - before).to_f, "category" => category, "message" => message, "level" => level, "data" => data }.compact
  end

  # Ingests one event, as an agent would send it, and returns its id.
  def ingest(breadcrumbs, at: @at)
    error = { "tx_type" => "web", "tx" => "Orders#create", "class" => "PaymentFailed", "message" => "card declined",
              "backtrace" => [ "app/models/payment.rb:12:in `charge'" ], "handled" => false, "uri" => "/orders" }
    event = error.merge("id" => SecureRandom.hex(16), "ts" => at.to_f)
    event["breadcrumbs"] = breadcrumbs if breadcrumbs
    document = {
      "v" => 1, "app" => "Shop", "host" => "web-1", "pid" => 1, "sent_at" => Time.now.to_f,
      "buckets" => [ { "ts" => at.to_i / 60 * 60, "errors" => [ error.merge("count" => 1, "last_at" => at.to_f) ],
                       "events" => [ event ] } ]
    }
    deliver(document.to_json, "Content-Type" => "application/json")
    event["id"]
  end

  def deliver(body, headers)
    post "/api/v1/ingest", params: body, headers: headers.merge("Authorization" => "Bearer nf_test")
    assert_response :accepted
  end

  def visit_event(id)
    group = ErrorGroup.find_by!(app_id: @shop.id)
    get "/apps/#{@shop.to_param}/errors/#{group.fingerprint}/events/#{id}"
    assert_response :success
  end

  def body_node = Nokogiri::HTML5(response.body).at("body")
  def text_of(node) = node.xpath(".//text()[not(ancestor::script) and not(ancestor::style)]").map(&:text).join(" ").squish
  def page_text = text_of(body_node)

  # The page's entry for one breadcrumb: the largest element around its
  # message that mentions none of the other messages.
  def entry(message, all_messages)
    others = all_messages - [ message ]
    node = body_node.xpath(".//text()[not(ancestor::script)]").find { |t| t.text.include?(message) }&.parent
    assert node, "expected the event page to list the breadcrumb #{message.inspect}"
    node = node.parent while node.name != "body" && others.none? { |other| node.parent.text.include?(other) }
    node
  end

  # --- the list --------------------------------------------------------------

  test "the event page lists each breadcrumb with its category, oldest first" do
    crumbs = [ crumb("SELECT alpha FROM carts", before: 4.5, category: "query"),
               crumb("POST api.stripe.com /v1/charges 402", before: 2.5, category: "http"),
               crumb("read cart-bravo", before: 1.2, category: "cache"),
               crumb("Charged card charlie", before: 0.3, category: "payment") ]
    visit_event(ingest(crumbs))
    messages = crumbs.map { |c| c["message"] }

    crumbs.each { |c| assert_includes text_of(entry(c["message"], messages)), c["category"] }
    positions = messages.map { |m| page_text.index(m) }
    assert_equal positions.sort, positions, "oldest first"
  end

  test "all 50 breadcrumbs are listed" do
    crumbs = (0..49).map { |i| crumb(format("step-%02d-end", i), before: 50 - i) }
    visit_event(ingest(crumbs))

    crumbs.each { |c| assert_includes page_text, c["message"] }
  end

  test "each breadcrumb shows its time relative to the error" do
    crumbs = [ crumb("first crumb", before: 4.5), crumb("second crumb", before: 1.2), crumb("third crumb", before: 0.3) ]
    visit_event(ingest(crumbs))
    messages = crumbs.map { |c| c["message"] }

    { "first crumb" => "4.5", "second crumb" => "1.2", "third crumb" => "0.3" }.each do |message, seconds|
      assert_match TIME_BEFORE.call(seconds), text_of(entry(message, messages))
    end
  end

  # --- levels ----------------------------------------------------------------

  # What sets an entry apart apart from its own text and time.
  def marking(node, message)
    elements = [ node, *node.css("*") ].map do |el|
      attrs = el.attributes.values.select { |a| a.name.match?(/\A(class|title|aria-label|data-.+)\z/) && !a.value.match?(/\A\d+\z/) }
      [ el.name, attrs.map { |a| [ a.name, a.value.gsub(/\d+/, "") ] }.sort ]
    end
    words = text_of(node).sub(message, "").gsub(/[-−+]?\d+(?:[.:]\d+)*\s?(?:ms|s\b)?/, "").squish
    [ elements, words ]
  end

  test "warnings and above are marked" do
    levels = { "plain one" => "info", "plain two" => "info", "careful" => "warning", "broken" => "error", "dead" => "fatal" }
    crumbs = levels.map.with_index { |(message, level), i| crumb(message, before: 9 - i, level: level) }
    visit_event(ingest(crumbs))
    marks = levels.keys.to_h { |m| [ m, marking(entry(m, levels.keys), m) ] }

    assert_equal marks["plain one"], marks["plain two"], "ordinary breadcrumbs look alike"
    %w[careful broken dead].each do |message|
      refute_equal marks["plain one"], marks[message], "the #{levels[message]} breadcrumb should be marked"
    end
  end

  # --- data ------------------------------------------------------------------

  test "a breadcrumb's data is there to expand" do
    crumbs = [ crumb("Charged card", before: 2.0, data: { "amount" => 5173, "reference" => "ref-zebra" }),
               crumb("Sent receipt", before: 1.0) ]
    visit_event(ingest(crumbs))

    value = body_node.xpath(".//text()[not(ancestor::script)]").find { |t| t.text.include?("ref-zebra") }
    assert value, "the data's values are on the page"
    assert_includes page_text, "amount"
    assert_includes page_text, "5173"
    assert_operator page_text.index("Charged card"), :<, page_text.index("ref-zebra"), "data follows its breadcrumb"
    assert_operator page_text.index("ref-zebra"), :<, page_text.index("Sent receipt")

    ancestors = value.ancestors.select(&:element?)
    collapsed_details = ancestors.any? { |a| a.name == "details" && !a.key?("open") } && ancestors.none? { |a| a.name == "summary" }
    hidden_with_toggle = ancestors.any? { |a| a.key?("hidden") } && body_node.css("[data-action]").any?
    assert collapsed_details || hidden_with_toggle, "data should start collapsed and be expandable"
  end

  test "HTML in breadcrumbs is escaped" do
    crumbs = [ crumb("<x-crumb>boom</x-crumb>", before: 1.0, category: "<x-cat>pay</x-cat>",
                     data: { "<x-key>k</x-key>" => "<x-value>v</x-value>" }) ]
    visit_event(ingest(crumbs))

    assert_select "x-crumb, x-cat, x-key, x-value", 0
    [ "<x-crumb>boom</x-crumb>", "<x-cat>pay</x-cat>", "<x-value>v</x-value>" ].each { |v| assert_includes page_text, v }
  end

  test "an event shows only its own breadcrumbs, and one from an older agent still has a page" do
    old = ingest(nil, at: @at - 120)
    new = ingest([ crumb("only on the new event", before: 1.0) ])

    visit_event(new)
    assert_includes page_text, "only on the new event"
    visit_event(old)
    refute_includes page_text, "only on the new event"
  end

  # --- end to end ------------------------------------------------------------

  test "what the agent saw before an error appears on that event's page" do
    RubyAPM.reset!
    RubyAPM.config.enabled = true
    RubyAPM.config.api_key = "nf_test"
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.endpoint = "http://127.0.0.1:1" # nothing leaves the test
    RubyAPM.config.flush_interval = 3_600          # only the test flushes
    RubyAPM.config.revision = "abc1234"
    RubyAPM.start!

    statement = "SELECT id FROM apps WHERE name = 'zz-secret-literal'"
    app = lambda do |_env|
      RubyAPM.set_transaction_name("Orders#create")
      ActiveRecord::Base.connection.select_all(statement)
      RubyAPM.add_breadcrumb("Charged card", category: "payment", data: { amount: 5 })
      sleep 1.2
      raise OrderFailed, "card declined"
    end
    assert_raises(OrderFailed) { RubyAPM::Middleware.new(app).call(Rack::MockRequest.env_for("/orders")) }

    body = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |b| body = b; true }
    reporter.flush
    deliver(body, "Content-Type" => "application/msgpack", "Content-Encoding" => "gzip")

    visit_event(ErrorEvent.find_by!(app_id: @shop.id).event_id)
    query = RubyAPM::SqlObfuscator.call(statement).sql
    assert_includes page_text, query
    refute_includes response.body, "zz-secret-literal"
    charged = text_of(entry("Charged card", [ "Charged card", query ]))
    assert_includes charged, "payment"
    assert_match(/[-−]1\.[234]\s?s\b/, charged)
  end
end

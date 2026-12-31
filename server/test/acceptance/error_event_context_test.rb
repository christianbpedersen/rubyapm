require "test_helper"
require "ruby_apm"

# The event page shows an event's tags, each of its contexts and its extra.
class ErrorEventContextAcceptanceTest < ActionDispatch::IntegrationTest
  class OrderFailed < StandardError; end

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_test")
    sign_in
  end

  teardown { RubyAPM.reset! }

  test "tags, contexts and extra set through the agent appear on the event page" do
    start_agent
    app = lambda do |_env|
      RubyAPM.set_transaction_name("Orders#create")
      RubyAPM.set_tags(tenant_zq: "acme-corp-31")
      RubyAPM.set_context("checkout_cart", { coupon_code: "SPRING-77" })
      RubyAPM.add_attribute("warehouse_ref", "WH-5521")
      raise OrderFailed, "card declined"
    end
    assert_raises(OrderFailed) { RubyAPM::Middleware.new(app).call(Rack::MockRequest.env_for("/orders")) }
    flush_agent

    get event_path(ErrorEvent.sole.event_id)

    assert_response :success
    %w[tenant_zq acme-corp-31 checkout_cart coupon_code SPRING-77 warehouse_ref WH-5521].each do |text|
      assert_includes page_text, text
    end
  end

  test "the event page shows every tag, each context and extra of that event only" do
    shown = ingest(
      "tags" => { "tenant_zq" => "acme-corp-31", "plan_zq" => "enterprise-x9" },
      "contexts" => {
        "checkout_cart" => { "total_cents" => 918_273, "items" => [ { "sku" => "SKU-4471" } ] },
        "billing_account" => { "owner" => { "reference" => "REF-6620" } },
        "huge_blob" => { "truncated" => true }
      },
      "extra" => { "queue" => "critical-q7", "jid" => "jid-0f9a8b", "adapter" => "SidekiqAdapterZ" }
    )
    other = ingest("tags" => { "tenant_zq" => "globex-88" }, "contexts" => { "refund_case" => { "n" => 1 } },
                   "extra" => { "queue" => "slow-q2" })

    get event_path(shown)

    assert_response :success
    [ "tenant_zq", "acme-corp-31", "plan_zq", "enterprise-x9",
      "checkout_cart", "total_cents", "918273", "SKU-4471",
      "billing_account", "REF-6620",
      "huge_blob", "truncated",
      "queue", "critical-q7", "jid-0f9a8b", "SidekiqAdapterZ" ].each do |text|
      assert_includes page_text, text
    end
    [ "globex-88", "refund_case", "slow-q2" ].each { |text| refute_includes page_text, text }

    get event_path(other)
    assert_includes page_text, "globex-88"
    refute_includes page_text, "acme-corp-31"
  end

  test "HTML in tags, contexts and extra is escaped" do
    id = ingest(
      "tags" => { "<x-tagkey>k</x-tagkey>" => "<x-tagval>v</x-tagval>" },
      "contexts" => { "<x-ctxname>c</x-ctxname>" => { "<x-ctxkey>k</x-ctxkey>" => "<x-ctxval>v</x-ctxval>" } },
      "extra" => { "<x-extrakey>k</x-extrakey>" => "<x-extraval>v</x-extraval>" }
    )

    get event_path(id)

    assert_response :success
    %w[tagkey tagval ctxname ctxkey ctxval extrakey extraval].each do |name|
      assert_select "x-#{name}", 0
      assert_includes page_text, "<x-#{name}>"
    end
  end

  test "events with and without the new fields both have a working page" do
    old = ingest({}) # as sent by an agent that predates tags, contexts and extra
    tagged = ingest("tags" => { "tenant_zq" => "acme-corp-31" })

    get event_path(old)
    assert_response :success
    assert_includes page_text, "card declined"

    get event_path(tagged)
    assert_response :success
    assert_includes page_text, "acme-corp-31"
  end

  private

  def start_agent
    RubyAPM.reset!
    RubyAPM.config.enabled = true
    RubyAPM.config.api_key = "nf_test"
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.endpoint = "http://127.0.0.1:1" # nothing leaves the test
    RubyAPM.config.flush_interval = 3_600          # only the test flushes
    RubyAPM.start!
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

  # Sends one event with the given extra fields and returns its id.
  def ingest(fields)
    at = Time.now.to_f - 60
    error = { "tx_type" => "web", "tx" => "Orders#create", "class" => "PaymentFailed", "message" => "card declined",
              "backtrace" => [ "app/models/payment.rb:12:in `charge'" ], "handled" => false, "uri" => "/orders" }
    event = error.merge("id" => SecureRandom.hex(16), "ts" => at).merge(fields)
    document = {
      "v" => 1, "app" => "Shop", "host" => "web-1", "pid" => 1, "sent_at" => Time.now.to_f,
      "buckets" => [ { "ts" => at.to_i / 60 * 60, "errors" => [ error.merge("count" => 1, "last_at" => at) ],
                       "events" => [ event ] } ]
    }
    post "/api/v1/ingest", params: document.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer nf_test" }
    assert_response :accepted
    event["id"]
  end

  def event_path(event_id)
    "/apps/#{@shop.to_param}/errors/#{ErrorEvent.find_by!(event_id: event_id).fingerprint}/events/#{event_id}"
  end

  # Visible text of the current page, one space between elements.
  def page_text
    body = Nokogiri::HTML5(response.body).at("body")
    body.xpath(".//text()[not(ancestor::script) and not(ancestor::style)]").map(&:text).join(" ").squish
  end
end

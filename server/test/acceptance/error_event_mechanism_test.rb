require "test_helper"

# The event page shows the event's mechanism next to handled/unhandled. Events
# arrive through the ingest API as documented in PROTOCOL.md.
class ErrorEventMechanismTest < ActionDispatch::IntegrationTest
  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    sign_in
  end

  [ "rack", "sidekiq", "active_job", "rails.error", "sentry", "manual" ].each do |mechanism|
    test "the event page shows mechanism #{mechanism} next to handled/unhandled" do
      handled = %w[sentry manual].include?(mechanism)
      event_id = ingest(mechanism: mechanism, handled: handled)

      assert_next_to_handled mechanism, event_id
    end
  end

  test "each event page of a group shows that event's own mechanism" do
    crashed = ingest(mechanism: "sidekiq", handled: false)
    reported = ingest(mechanism: "manual", handled: true)

    assert_next_to_handled "sidekiq", crashed
    refute_match(/\bmanual\b/, page_text)
    assert_next_to_handled "manual", reported
    refute_match(/\bsidekiq\b/, page_text)
  end

  private

  # Stores one event and returns its id.
  def ingest(mechanism:, handled:)
    at = Time.now.to_f - 120
    error = { "tx_type" => "web", "tx" => "Orders#create", "class" => "PaymentFailed", "message" => "card declined",
              "backtrace" => [ "app/models/payment.rb:12:in `charge'" ], "handled" => handled, "uri" => "/orders" }
    event = error.merge("id" => SecureRandom.hex(16), "ts" => at, "mechanism" => mechanism)
    document = {
      "v" => 1, "app" => @shop.name, "host" => "web-1", "pid" => 1, "sent_at" => Time.now.to_f,
      "buckets" => [ { "ts" => at.to_i / 60 * 60, "errors" => [ error.merge("count" => 1, "last_at" => at) ],
                       "events" => [ event ] } ]
    }
    post "/api/v1/ingest", params: document.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{@shop.api_key}" }
    assert_response :accepted
    event["id"]
  end

  def page_text
    body = Nokogiri::HTML5(response.body).at("body")
    body.xpath(".//text()[not(ancestor::script) and not(ancestor::style)]").map(&:text).join(" ").squish
  end

  # "Next to": only punctuation or a short label such as "Mechanism" or "caught
  # by" between the handled value and the mechanism, in either order.
  def assert_next_to_handled(mechanism, event_id)
    fingerprint = ErrorGroup.find_by!(app_id: @shop.id).fingerprint
    get "/apps/#{@shop.to_param}/errors/#{fingerprint}/events/#{event_id}"
    assert_response :success

    handled = /(?:\bunhandled\b|\bnot handled\b|\bhandled\b(?:\W+(?:yes|no)\b)?)/i
    value = /(?<![\w.])#{Regexp.escape(mechanism)}(?![\w])/i
    gap = /\W*(?:(?:mechanism|via|by|from|caught|captured|reported)\b\W*){0,3}/i
    assert_match(/#{handled}#{gap}#{value}|#{value}#{gap}#{handled}/, page_text,
                 "expected #{mechanism.inspect} next to handled/unhandled")
  end
end

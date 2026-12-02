require "test_helper"

# Error groups reported by agents 0.2.3+ carry a "handled" flag: exceptions
# the app caught and reported (e.g. to Sentry) without failing the request.
class HandledErrorsTest < ActiveSupport::TestCase
  setup { @shop = App.create!(name: "Handled", api_key: "nf_handled") }

  def ingest(errors)
    doc = { "v" => 1, "app" => "Handled", "buckets" => [{ "id" => SecureRandom.uuid, "ts" => (Time.now.to_i / 60) * 60,
                                                            "transactions" => [], "sql" => [], "errors" => errors }] }
    Ingestor.new(@shop, doc, bytes: 1).call
  end

  def error(handled)
    { "tx_type" => "web", "tx" => "Payments#create", "class" => "PaymentFailed", "message" => "card declined",
      "backtrace" => ["app/services/pay.rb:3"], "count" => 1, "last_at" => Time.now.to_f, "handled" => handled }.compact
  end

  test "handled stays true only while every occurrence was handled" do
    ingest([error(true)])
    group = ErrorGroup.find_by!(app_id: @shop.id)
    assert group.handled
    ingest([error(true)])
    assert group.reload.handled
    ingest([error(nil)]) # an older agent, or an occurrence that failed its request
    refute group.reload.handled
    assert_equal 3, group.total_count
  end
end

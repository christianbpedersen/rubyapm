require "test_helper"

class ErrorEventStorageTest < ActionDispatch::IntegrationTest
  setup { @app = App.create!(name: "Shop", api_key: "nf_test") }

  def event(id, **overrides)
    { "id" => id, "ts" => Time.now.to_f, "tx_type" => "web", "tx" => "Orders#create", "class" => "Boom",
      "message" => "boom", "backtrace" => ["app/a.rb:1"], "handled" => false, "uri" => "/orders" }.merge(overrides.stringify_keys)
  end

  def ingest(events)
    row = event("0" * 32).slice("tx_type", "tx", "class", "message", "backtrace").merge("count" => events.size)
    Ingestor.new(@app, { "v" => 1, "buckets" => [{ "ts" => Time.now.to_i / 60 * 60, "errors" => [row], "events" => events }] }).call
  end

  test "an event is filed under the group that counted it, whatever its own backtrace" do
    ingest([event("a" * 32), event("b" * 32, backtrace: ["app/b.rb:9"])])

    assert_equal [ErrorGroup.sole.fingerprint], ErrorEvent.distinct.pluck(:fingerprint)
  end

  test "unstorable bytes and malformed events do not fail the document" do
    ingest([event("c" * 32, uri: "/\xFF\u0000".b, ts: Float::NAN), event("not-an-id"), "junk"])

    assert_equal ["c" * 32], ErrorEvent.pluck(:event_id)
  end

  test "events are pruned with old data and removed with their app" do
    ingest([event("d" * 32, ts: 30.days.ago.to_f), event("e" * 32)])
    Maintenance.prune(8.days.ago)
    assert_equal ["e" * 32], ErrorEvent.pluck(:event_id)

    @app.destroy_with_data!
    assert_equal 0, ErrorEvent.count
  end
end

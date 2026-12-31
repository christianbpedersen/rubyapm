require "test_helper"

# Which occurrences count as coming back: only those after the group was
# resolved, however late or skewed the agent's report of them is.
class ErrorRegressionTimingTest < ActionDispatch::IntegrationTest
  setup do
    @app = App.create!(name: "Shop", api_key: "nf_shop")
    ingest
    @group = ErrorGroup.find_by!(app_id: @app.id)
    @group.change_status!("resolved", by: User.create!(email: "dev@example.com", password: "correct horse battery"))
  end

  test "an error raised before the resolve but delivered after it is not a regression" do
    travel 1.minute
    ingest(age: 90)

    assert_equal "resolved", @group.reload.status
    assert_nil @group.regressed_at
    assert_equal 2, @group.total_count
  end

  test "an agent clock that is behind does not hide a regression" do
    travel 1.minute
    ingest(skew: -1.hour)

    assert_equal "unresolved", @group.reload.status
    assert_in_delta Time.current, @group.regressed_at, 1
  end

  test "an agent clock that is ahead does not turn an old error into a regression" do
    travel 1.minute
    ingest(age: 90, skew: 1.hour)

    assert_equal "resolved", @group.reload.status
  end

  test "a job that started before the resolve and failed after it is a regression" do
    travel 1.minute
    ingest(age: 300, raised_age: 5)

    assert_equal "unresolved", @group.reload.status
    assert_in_delta 5.seconds.ago, @group.regressed_at, 1
  end

  test "the status history shows that an occurrence reopened the group" do
    travel 1.minute
    ingest

    change = @group.status_changes.order(:id).last
    assert_equal [ "unresolved", "a new occurrence", nil ], [ change.status, change.user_name, change.user_id ]
  end

  private

  # +age+: seconds between the transaction starting and the agent sending.
  # +raised_age+: the same for the event, when the error was raised.
  def ingest(age: 0, raised_age: nil, skew: 0)
    now = (Time.current + skew).to_f
    error = { "tx_type" => "job", "tx" => "SyncJob", "class" => "SyncError", "message" => "boom",
              "backtrace" => [ "app/jobs/sync_job.rb:3" ], "count" => 1, "last_at" => now - age }
    events = []
    events << error.slice("tx_type", "tx", "class", "message", "backtrace").merge("id" => SecureRandom.hex(16), "ts" => now - raised_age) if raised_age
    bucket = { "id" => SecureRandom.uuid, "ts" => (now.to_i / 60) * 60, "errors" => [ error ], "events" => events }
    Ingestor.new(@app, { "v" => 1, "host" => "web-1", "pid" => 1, "sent_at" => now, "buckets" => [ bucket ] }).call
  end
end

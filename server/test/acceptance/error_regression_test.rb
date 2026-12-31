require "test_helper"

# A resolved error that comes back is reopened as a regression.
#
# The ticket names no column for the mark or its time, so the tests read both
# from the pages: the mark is any "Regressed"/"Regression" wording in the
# group's row on the errors list, or on the group page outside its status
# history. Occurrences arrive through the ingest API, as from the agent.
class ErrorRegressionTest < ActionDispatch::IntegrationTest
  MARK = /regress(ed|ion)/i
  REVISION = "c0ffee1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f6a7b".freeze
  LATER_REVISION = "badcab1e9f8e7d6c5b4a39281706f5e4d3c2b1a0".freeze

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    travel_to(10.days.ago) { ingest(@shop, "OldBugError", "OpenOrderError", "NoisyError") }
    @bug = group(@shop, "OldBugError")
    @open = group(@shop, "OpenOrderError")
    @noise = group(@shop, "NoisyError")
  end

  test "an occurrence of a resolved group sets it back to unresolved and marks it regressed" do
    other = App.create!(name: "Other", api_key: "nf_other")
    travel_to(10.days.ago) { ingest(other, "OldBugError") }
    twin = group(other, "OldBugError")
    set_status(@bug, "resolved", at: 5.days.ago)
    set_status(twin, "resolved", at: 5.days.ago)
    assert_not_marked @bug

    ingest(@shop, "OldBugError", "OpenOrderError")

    assert_equal "unresolved", @bug.reload.status
    assert_equal 2, @bug.total_count
    assert_marked @bug
    assert_not_marked @open
    assert_equal "resolved", twin.reload.status, "the same error in another app did not occur"
    assert_not_marked twin
  end

  test "a resolved group stays resolved until it actually occurs again" do
    bucket = bucket_for("OldBugError")
    travel_to(6.days.ago) { deliver(@shop, [bucket]) }
    set_status(@bug, "resolved", at: 5.days.ago)

    # The agent re-sends a bucket the server already counted, and another error occurs.
    deliver(@shop, [bucket])
    ingest(@shop, "OpenOrderError")
    assert_equal "resolved", @bug.reload.status
    assert_not_marked @bug

    ingest(@shop, "OldBugError")
    assert_equal "unresolved", @bug.reload.status
    assert_marked @bug
  end

  test "the regressed group is back on the default errors list, marked there" do
    set_status(@bug, "resolved", at: 5.days.ago)
    ingest(@shop, "OldBugError", "OpenOrderError")

    sign_in_fresh
    get "/apps/#{@shop.to_param}/errors"
    assert_response :success
    assert_match MARK, list_row(@bug)
    assert_no_match MARK, list_row(@open)
  end

  test "the group page shows when the group regressed" do
    set_status(@bug, "resolved", at: 5.days.ago)
    regressed_at = 3.days.ago
    travel_to(regressed_at) { ingest(@shop, "OldBugError") }
    # A further occurrence must not move the time of the regression.
    travel_to(10.minutes.ago) { ingest(@shop, "OldBugError") }

    assert_regressed_at @bug, regressed_at, "3"
  end

  test "resolving again clears the mark, and a further occurrence regresses it anew" do
    set_status(@bug, "resolved", at: 9.days.ago)
    travel_to(8.days.ago) { ingest(@shop, "OldBugError", revision: REVISION) }
    assert_marked @bug

    set_status(@bug, "resolved", at: 5.days.ago)
    assert_equal "resolved", @bug.reload.status
    assert_not_marked @bug
    assert_no_match MARK, row_on_list(@bug, status: "resolved")
    assert_not_includes group_page_text(@bug), REVISION.first(7)

    regressed_at = 2.days.ago
    travel_to(regressed_at) { ingest(@shop, "OldBugError") }
    assert_equal "unresolved", @bug.reload.status
    assert_marked @bug
    assert_regressed_at @bug, regressed_at, "2"
    assert_not_includes group_page_text(@bug), REVISION.first(7), "this regression's document had no revision"
  end

  test "a regression from a document with a revision names that deployment on the group page" do
    set_status(@bug, "resolved", at: 5.days.ago)
    travel_to(2.days.ago) { ingest(@shop, "OldBugError", revision: REVISION) }
    assert Deployment.exists?(app_id: @shop.id, revision: REVISION)
    # Later occurrences from a newer deployment did not cause the regression.
    ingest(@shop, "OldBugError", revision: LATER_REVISION)

    text = group_page_text(@bug)
    assert_match MARK, text
    assert_includes text, REVISION.first(7)
    assert_not_includes text, LATER_REVISION.first(7)
  end

  test "the deployment named is the regressing document's, even if it was first seen earlier" do
    travel_to(7.days.ago) { ingest(@shop, "OpenOrderError", revision: REVISION) }
    travel_to(6.days.ago) { ingest(@shop, "OpenOrderError", revision: LATER_REVISION) }
    set_status(@bug, "resolved", at: 5.days.ago)

    # A process still running the older revision raises the error.
    ingest(@shop, "OldBugError", revision: REVISION)

    text = group_page_text(@bug)
    assert_includes text, REVISION.first(7)
    assert_not_includes text, LATER_REVISION.first(7)
  end

  test "occurrences of ignored groups don't change their status" do
    set_status(@noise, "ignored", at: 5.days.ago)
    set_status(@bug, "resolved", at: 5.days.ago)

    ingest(@shop, "NoisyError", "OldBugError", revision: REVISION)

    assert_equal "ignored", @noise.reload.status
    assert_equal 2, @noise.total_count
    assert_not_marked @noise
    assert_not_includes group_page_text(@noise), REVISION.first(7)
    assert_equal "unresolved", @bug.reload.status
    assert_marked @bug
  end

  test "a group that was reopened by hand is not a regression when it occurs" do
    set_status(@open, "resolved", at: 5.days.ago)
    set_status(@open, "unresolved", at: 4.days.ago)
    set_status(@bug, "resolved", at: 5.days.ago)

    ingest(@shop, "OpenOrderError", "OldBugError")

    assert_not_marked @open
    assert_marked @bug
  end

  private

  def bucket_for(*classes)
    errors = classes.map do |name|
      { "tx_type" => "web", "tx" => "Orders#create", "class" => name, "message" => "#{name} happened",
        "backtrace" => ["app/models/#{name.underscore}.rb:3"], "count" => 1, "last_at" => Time.now.to_f }
    end
    { "id" => SecureRandom.uuid, "ts" => (Time.now.to_i / 60) * 60, "transactions" => [], "sql" => [], "errors" => errors }
  end

  def deliver(app, buckets, revision: nil)
    doc = { "v" => 1, "app" => app.name, "host" => "web-1", "pid" => 1, "sent_at" => Time.now.to_f, "buckets" => buckets }
    doc.merge!("revision" => revision, "booted_at" => Time.now.to_f) if revision
    post "/api/v1/ingest", params: doc.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
  end

  def ingest(app, *classes, revision: nil) = deliver(app, [bucket_for(*classes)], revision: revision)

  def group(app, error_class) = ErrorGroup.find_by!(app_id: app.id, error_class: error_class)

  def group_path(group) = "/apps/#{group.app.to_param}/errors/#{group.fingerprint}"

  def sign_in_fresh
    reset!
    sign_in
  end

  # Changes the status the way the group page's buttons do, as of +at+.
  def set_status(group, status, at:)
    travel_to(at) do
      sign_in_fresh
      patch "#{group_path(group)}/status", params: { to: status }
      assert_response :see_other
    end
    reset!
  end

  # The group page's main text, without the log of who changed the status.
  def group_page_main(group)
    sign_in_fresh
    get group_path(group)
    assert_response :success
    main = css_select("main").first.dup
    main.css(".panel").each { |p| p.remove if p.at_css("h2")&.text.to_s.match?(/history/i) }
    main
  end

  def group_page_text(group) = group_page_main(group).text.squish

  def list_row(group)
    row = css_select("main tr").find { |tr| tr.at_css("a[href*='/errors/#{group.fingerprint}']") }
    assert row, "#{group.error_class} is not on the list at #{request.fullpath}"
    row.text.squish
  end

  # The group's row on the list filtered by +status+, over a window that holds every occurrence.
  def row_on_list(group, status:)
    sign_in_fresh
    get "/apps/#{group.app.to_param}/errors", params: { status: status, from: 11.days.ago.to_i, to: Time.now.to_i }
    assert_response :success
    list_row(group)
  end

  def assert_marked(group)
    assert_match MARK, group_page_text(group), "#{group.error_class}'s page doesn't say it regressed"
    assert_match MARK, row_on_list(group, status: group.reload.status), "#{group.error_class} is not marked on the list"
  end

  def assert_not_marked(group)
    assert_no_match MARK, group_page_text(group), "#{group.error_class}'s page says it regressed"
    assert_no_match MARK, row_on_list(group, status: group.reload.status), "#{group.error_class} is marked on the list"
  end

  # Some part of the page about the regression (not first or last seen) gives its date or age.
  def assert_regressed_at(group, time, days_ago)
    t = time.utc
    dates = [t.strftime("%Y-%m-%d"), t.strftime("%b %-d"), t.strftime("%B %-d"), t.strftime("%-d %b"), t.strftime("%-d %B")]
    shown = Regexp.union(*dates.map { |d| /#{d}(?!\d)/ }, /(?<!\d)#{days_ago} ?(days?|d) ago/)

    parts = group_page_main(group).css("*").map { |node| node.text.squish }
    found = parts.any? { |s| s.match?(MARK) && s.match?(shown) && !s.match?(/first seen|last seen/i) }
    assert found, "the group page doesn't say when the group regressed (expected #{days_ago} days ago or #{dates.first})"
  end
end

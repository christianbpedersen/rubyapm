require "test_helper"

# The errors list has a "First seen" column (all time) and badges as "new" the
# groups first seen less than 24 hours ago.
#
# Sorting by the column is in errors_first_seen_sort_test.rb.
class ErrorsFirstSeenTest < ActionDispatch::IntegrationTest
  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    sign_in
  end

  test "the list shows how long ago each group first occurred" do
    ingest("MinutesError", at: 10.minutes.ago)
    ingest("HoursError", at: 5.hours.ago)
    ingest("HoursError", at: 2.minutes.ago)
    ingest("DaysError", at: 3.days.ago)
    ingest("DaysError", at: 1.minute.ago)

    get errors_path

    assert_first_seen "MinutesError", /10 ?(minutes?|mins?|m)/
    assert_first_seen "HoursError", /5 ?(hours?|hrs?|h)/
    assert_first_seen "DaysError", /3 ?(days?|d)/
  end

  test "First seen is all time, whatever window is selected" do
    first = 10.days.ago
    middle = 3.days.ago
    group = ingest("OldError", at: first)
    ingest("OldError", at: middle)
    ingest("OldError", at: 1.minute.ago)

    windows = [ {}, { range: "24h" }, { from: (middle - 1.hour).to_i, to: (middle + 1.hour).to_i } ]
    windows.each do |window|
      get errors_path, params: window

      assert_first_seen "OldError", /10 ?(days?|d)/
      assert_equal group.first_seen_at.to_i, first_seen_cell("OldError")["data-sort-value"].to_f.to_i,
                   "the cell should sort by the first occurrence (#{window})"
    end
  end

  test "a group first seen less than 24 hours ago is badged new" do
    ingest("JustStartedError", at: 1.minute.ago)
    ingest("AlmostADayError", at: 23.hours.ago)
    ingest("AlmostADayError", at: 2.minutes.ago)

    get errors_path

    assert new_badge?("JustStartedError"), "a group first seen a minute ago should be badged new"
    assert new_badge?("AlmostADayError"), "a group first seen 23 hours ago should be badged new"
  end

  test "a group first seen more than 24 hours ago is not badged new, even if it just occurred" do
    ingest("FreshError", at: 10.minutes.ago)
    ingest("JustOverADayError", at: 25.hours.ago)
    ingest("JustOverADayError", at: 1.minute.ago)
    ingest("AncientError", at: 40.days.ago)
    ingest("AncientError", at: 1.minute.ago)

    get errors_path

    assert new_badge?("FreshError"), "a group first seen 10 minutes ago should be badged new"
    refute new_badge?("JustOverADayError"), "first seen 25 hours ago is not new"
    refute new_badge?("AncientError"), "first seen 40 days ago is not new"
  end

  private

  # Posts one occurrence dated +at+ through the ingest API.
  def ingest(error_class, at:)
    bucket = {
      id: SecureRandom.uuid, ts: (at.to_i / 60) * 60, sql: [], transactions: [],
      errors: [ { tx_type: "web", tx: "Orders#create", class: error_class, message: "boom",
                  backtrace: [ "app/models/order.rb:3" ], count: 1, last_at: at.to_f } ]
    }
    post "/api/v1/ingest", params: { v: 1, app: @shop.name, buckets: [ bucket ] }.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{@shop.api_key}" }
    assert_response :accepted
    ErrorGroup.find_by!(app_id: @shop.id, error_class: error_class)
  end

  def errors_path = "/apps/#{@shop.to_param}/errors"

  def error_row(error_class)
    assert_response :success
    row = css_select("main table tbody tr").find { |tr| tr.css("a").any? { |a| a.text.strip == error_class } }
    assert row, "#{error_class} is not in the errors list"
    row
  end

  def first_seen_cell(error_class)
    headers = css_select("main table thead th").map { |th| th.text.squish }
    index = headers.index("First seen")
    assert index, "the errors list has no \"First seen\" column, only #{headers}"
    error_row(error_class).css("td")[index]
  end

  # +age+ is the number and unit, e.g. "3 days" or "3d", with or without
  # "about" and "ago". A badge in the same cell is not part of the age.
  def assert_first_seen(error_class, age)
    cell = first_seen_cell(error_class).dup
    cell.css(".badge").remove
    assert_match(/\A(about )?#{age.source}( ago)?\z/, cell.text.squish, "First seen of #{error_class}")
  end

  def new_badge?(error_class)
    error_row(error_class).css(".badge").any? { |badge| badge.text.squish.casecmp?("new") }
  end
end

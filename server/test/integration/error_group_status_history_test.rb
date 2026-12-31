require "test_helper"

class ErrorGroupStatusHistoryTest < ActionDispatch::IntegrationTest
  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    @group = ErrorGroup.create!(app: @shop, fingerprint: "abc", error_class: "BoomError", message: "boom")
    sign_in
  end

  def change(to, **query) = patch("/apps/#{@shop.to_param}/errors/abc/status", params: query.merge(to: to))

  test "every change stays in the history, and repeating one records nothing" do
    change "resolved"
    change "resolved"
    change "ignored"

    assert_equal %w[resolved ignored], @group.status_changes.order(:id).pluck(:status)
    get "/apps/#{@shop.to_param}/errors/abc"
    assert_select "td", /Resolved by/
    assert_select "td", /Ignored by/
  end

  test "an unknown status is rejected" do
    change "deleted"
    assert_response :unprocessable_entity
    assert_equal "unresolved", @group.reload.status
  end

  test "the time window survives a change" do
    change "resolved", range: "24h"
    assert_redirected_to "/apps/#{@shop.to_param}/errors/abc?range=24h"
  end

  test "history outlives its author and goes with the app" do
    change "resolved"
    name = @group.status_changes.sole.user_name
    User.delete_all
    assert_equal [nil, name], @group.status_changes.sole.values_at(:user_id, :user_name)

    @shop.destroy_with_data!
    assert_equal 0, ErrorGroupStatusChange.count
  end

  test "the status filter applies before the group limit" do
    ts = 1.minute.ago.beginning_of_minute
    groups = (1..201).map { |i| { app_id: @shop.id, fingerprint: "r#{i}", error_class: "E#{i}", status: "resolved" } }
    ErrorGroup.insert_all!(groups)
    rollups = groups.map { |g| { app_id: @shop.id, ts: ts, fingerprint: g[:fingerprint], tx_type: "web", tx_name: "A#b", count: 10 } }
    ErrorRollup.insert_all!(rollups + [{ app_id: @shop.id, ts: ts, fingerprint: "abc", tx_type: "web", tx_name: "A#b", count: 1 }])

    assert_equal [@group], Metrics.new(@shop).error_groups(status: "unresolved").map { |e| e[:group] }
  end
end

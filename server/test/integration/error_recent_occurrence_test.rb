require "test_helper"

class ErrorRecentOccurrenceTest < ActionDispatch::IntegrationTest
  # "Show that time" opens the last occurrence ±1 hour, which reaches past now
  # for a recent one. The chart leaves out the bin still filling; the count
  # must not.
  test "the link to an occurrence from seconds ago counts it" do
    app = App.create!(name: "Shop", api_key: "nf_shop")
    sign_in
    travel_to Time.utc(2026, 12, 31, 15, 7, 40) do
      group = ErrorGroup.create!(app_id: app.id, fingerprint: "abc", error_class: "Boom", message: "m", backtrace: [],
                                 total_count: 1, first_seen_at: 20.seconds.ago, last_seen_at: 20.seconds.ago)
      ErrorRollup.create!(app_id: app.id, fingerprint: group.fingerprint, tx_type: "web", tx_name: "A#b",
                          ts: Time.current.beginning_of_minute, count: 1)

      get "/apps/#{app.id}/errors/abc", params: { from: 3.days.ago.to_i, to: 2.days.ago.to_i }
      get css_select("a").find { |a| a.text == "Show that time" }["href"]

      tile = css_select(".tile").find { |t| t.at_css(".label").text == "In window" }
      assert_equal "1", tile.at_css(".value").text.strip
    end
  end
end

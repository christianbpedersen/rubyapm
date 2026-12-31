require "application_system_test_case"

# An error page whose window has no occurrences says when the error was last
# seen, in the viewer's zone like every other clock time on that page.
class ErrorLastSeenTimeZoneTest < ApplicationSystemTestCase
  PASSWORD = "correct horse battery staple"

  setup do
    travel_to Time.utc(2026, 1, 15, 1, 0, 0)

    @app = App.create!(name: "shop")
    seen = Time.utc(2026, 1, 14, 23, 30)
    @group = ErrorGroup.create!(app_id: @app.id, fingerprint: "boom", error_class: "RuntimeError", message: "boom",
                                total_count: 1, first_seen_at: seen, last_seen_at: seen)
    ErrorRollup.create!(app_id: @app.id, fingerprint: "boom", tx_type: "web", tx_name: "A#b", ts: seen, count: 1)
    @user = User.create!(email: "admin@example.com", role: "admin", password: PASSWORD)
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
  end

  test "Copenhagen: the last occurrence outside the window is shown in local time" do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "Europe/Copenhagen")
    visit login_path
    find("input[name=email]").set(@user.email)
    find("input[name=password]").set(PASSWORD)
    find("form [type=submit]").click
    assert_current_path root_path

    visit app_error_path(@app, @group.fingerprint, from: 3.days.ago.to_i, to: 2.days.ago.to_i)
    assert_text "Last seen Jan 15, 2026 00:30 GMT+1"
    assert_no_text(/\bUTC\b/)
  end
end

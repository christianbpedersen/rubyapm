require "application_system_test_case"

# The error page's status history shows its times in the viewer's zone, like
# every other clock time on that page.
class ErrorStatusHistoryTimeZoneTest < ApplicationSystemTestCase
  PASSWORD = "correct horse battery staple"

  setup do
    travel_to Time.utc(2026, 1, 15, 1, 0, 0)

    @app = App.create!(name: "shop")
    @group = ErrorGroup.create!(app_id: @app.id, fingerprint: "boom", error_class: "RuntimeError", message: "boom",
                                total_count: 1, first_seen_at: Time.current, last_seen_at: Time.current)
    @user = User.create!(email: "admin@example.com", role: "admin", password: PASSWORD)
    travel_to(Time.utc(2026, 1, 14, 23, 30)) { @group.change_status!("resolved", by: @user) }
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
  end

  test "Copenhagen: a status change is listed in local time, also after a change morphs the page" do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "Europe/Copenhagen")
    visit login_path
    find("input[name=email]").set(@user.email)
    find("input[name=password]").set(PASSWORD)
    find("form [type=submit]").click
    assert_current_path root_path

    visit app_error_path(@app, @group.fingerprint)
    assert_text "Jan 15, 2026 00:30 GMT+1"
    assert_no_text(/\bUTC\b/)

    click_button "Reopen"
    assert_text "Reopened by"
    assert_text "Jan 15, 2026 02:00 GMT+1"
    assert_text "Jan 15, 2026 00:30 GMT+1"
    assert_no_text(/\bUTC\b/)
  end
end

require "application_system_test_case"

# The error page's event list and each event's own page show their times in the
# viewer's zone, like every other clock time in the dashboard.
class ErrorEventTimeZoneTest < ApplicationSystemTestCase
  PASSWORD = "correct horse battery staple"

  setup do
    travel_to Time.utc(2026, 1, 15, 1, 0, 0)

    @app = App.create!(name: "shop")
    @group = ErrorGroup.create!(app_id: @app.id, fingerprint: "boom", error_class: "RuntimeError", message: "boom",
                                total_count: 1, first_seen_at: Time.current, last_seen_at: Time.current)
    ErrorEvent.create!(app_id: @app.id, event_id: "a" * 32, fingerprint: "boom",
                       ts: Time.utc(2026, 1, 15, 0, 45, Rational("45.123")), data: { "class" => "RuntimeError" })
    @user = User.create!(email: "admin@example.com", role: "admin", password: PASSWORD)
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
  end

  test "Copenhagen: the event list and the event page show local time, also after a morph" do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "Europe/Copenhagen")
    visit login_path
    find("input[name=email]").set(@user.email)
    find("input[name=password]").set(PASSWORD)
    find("form [type=submit]").click
    assert_current_path root_path

    visit app_error_path(@app, @group.fingerprint)
    assert_text "Jan 15 01:45:45 GMT+1"
    assert_no_text(/\bUTC\b/)
    morph
    assert_text "Jan 15 01:45:45 GMT+1"
    assert_no_text(/\bUTC\b/)

    click_link "Jan 15 01:45:45 GMT+1"
    assert_text "2026-01-15 01:45:45.123 GMT+1"
    assert_no_text(/\bUTC\b/)
    morph
    assert_text "2026-01-15 01:45:45.123 GMT+1"
    assert_no_text(/\bUTC\b/)
  end

  private

  # What the auto-refresh does: morph the page back to the server's markup.
  def morph
    execute_script("window.morphed = false; document.addEventListener('turbo:morph', () => { window.morphed = true }, { once: true })")
    execute_script("Turbo.visit(location.href, { action: 'replace' })")
    assert_eventually { evaluate_script("window.morphed") }
  end

  def assert_eventually
    Timeout.timeout(Capybara.default_max_wait_time) { sleep 0.05 until yield }
    assert true
  end
end

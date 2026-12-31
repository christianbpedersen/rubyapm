require "application_system_test_case"

# Clicking the "First seen" header on the errors list orders the rows by when
# each group first occurred; clicking again reverses them.
class ErrorsFirstSeenSortTest < ApplicationSystemTestCase
  PASSWORD = "correct horse battery staple"

  setup do
    @app = App.create!(name: "shop")
    User.create!(email: "admin@example.com", role: "admin", password: PASSWORD)

    # Ordered by count, by last seen, by name and by first seen, these four
    # come out differently. The ages also sort wrongly if only their numbers
    # are compared ("10 minutes", "5 hours", "3 days", "about 1 month").
    create_group("AlphaError", count: 30, first: 3.days.ago, last: 1.minute.ago)
    create_group("BravoError", count: 1, first: 10.minutes.ago, last: 10.minutes.ago)
    create_group("CharlieError", count: 20, first: 40.days.ago, last: 2.minutes.ago)
    create_group("DeltaError", count: 10, first: 5.hours.ago, last: 5.minutes.ago)

    visit login_path
    find("input[name=email]").set("admin@example.com")
    find("input[name=password]").set(PASSWORD)
    find("form [type=submit]").click
    assert_current_path root_path
  end

  test "clicking First seen orders the rows newest or oldest first, and again reverses them" do
    newest_first = %w[BravoError DeltaError AlphaError CharlieError]

    visit app_errors_path(@app)
    assert_equal %w[AlphaError CharlieError DeltaError BravoError], listed, "setup: the list starts ordered by count"
    assert_selector "main thead th", text: /\AFirst seen\z/i
    assert_selector "main thead th.sortable" # the table's controller is connected

    click_first_seen
    first_order = wait_for_order(newest_first, newest_first.reverse)

    click_first_seen
    wait_for_order(first_order.reverse)
  end

  private

  def create_group(name, count:, first:, last:)
    ErrorGroup.create!(app_id: @app.id, fingerprint: name.downcase, error_class: name, message: "boom",
                       total_count: count, first_seen_at: first, last_seen_at: last)
    ErrorRollup.insert_all([ { app_id: @app.id, ts: last.beginning_of_minute, fingerprint: name.downcase,
                               tx_type: "web", tx_name: "Orders#create", count: count } ], record_timestamps: false)
  end

  def click_first_seen
    header = find("main thead th", text: /\AFirst seen\z/i)
    (header.all("a, button").first || header).click
  end

  def listed
    all("main tbody tr td:first-child a").map(&:text)
  end

  # Waits until the rows are in one of +orders+ and returns it.
  def wait_for_order(*orders)
    seen = nil
    page.document.synchronize(Capybara.default_max_wait_time, errors: [ Minitest::Assertion ]) do
      seen = listed
      raise Minitest::Assertion, "expected the rows as #{orders.join(' or ')}, got #{seen}" unless orders.include?(seen)
    end
    seen
  end
end

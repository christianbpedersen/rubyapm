require "test_helper"

# The Errors page lists every group of the tab's status (and assignee), whether
# or not it occurred in the selected window.
class ErrorListBeyondWindowTest < ActionDispatch::IntegrationTest
  TX = "OrdersController#create"
  STATUSES = %w[unresolved resolved ignored].freeze
  # "5 more groups", "5 groups are not shown", "Not shown: 5", ...
  NOT_SHOWN = /(not|n['’]t) (be(ing)? )?(shown|listed|displayed)|\b(omitted|hidden)\b|\b[\d,]+ (more|older|other)\b/i

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    @me = sign_in
  end

  STATUSES.each do |status|
    test "#{status} group without an occurrence in the window is listed under its tab with Count 0" do
      at = 3.hours.ago
      group = ingest("Old#{status.capitalize}Error", at: at)
      change_status(group, status)

      [ {}, { range: "30m" }, { range: "1h" },
        { from: 3.days.ago.to_i, to: 2.days.ago.to_i },
        { from: 1.hour.ago.to_i, to: Time.now.to_i } ].each do |window|
        visit_errors(status: status, **window)

        assert_equal [ group.error_class ], listed, "#{status} tab, #{window}"
        assert_old_row(group, at)
        assert_equal 1, group_tile(status)
        assert_equal 0, tile("Errors"), "the Errors tile stays limited to the window"
      end

      (STATUSES - [ status ]).each do |other|
        visit_errors(status: other)
        assert_empty listed, "a #{status} group must not be on the #{other} tab"
        assert_equal 0, group_tile(other)
      end
    end

    test "#{status} group assigned to me and without an occurrence in the window is under Assigned to me" do
      at = 3.hours.ago
      mine = ingest("MineError", at: at)
      theirs = ingest("TheirsError", at: at)
      nobodys = ingest("NobodysError", at: at)
      teammate = User.create!(email: "priya@example.com", role: "member", password: AuthHelpers::PASSWORD)
      assign(mine, @me)
      assign(theirs, teammate)
      [ mine, theirs, nobodys ].each { |g| change_status(g, status) }

      visit_errors(status: status, assigned: "me")

      assert_equal %w[MineError], listed
      assert_old_row(mine, at)
      assert_equal 1, group_tile(status)

      visit_errors(status: status)
      assert_equal %w[MineError NobodysError TheirsError], listed.sort
      assert_equal 3, group_tile(status)
    end

    test "#{status} group whose rollups were pruned by retention is still listed" do
      at = 10.days.ago
      group = ingest("PrunedError", at: at)
      change_status(group, status)
      assign(group, @me)
      Maintenance.prune(Maintenance::RETENTION_DAYS.days.ago)
      assert_not ErrorRollup.exists?(app_id: @shop.id), "setup: the rollups should be pruned"

      [ {}, { range: "7d" }, { assigned: "me" } ].each do |params|
        visit_errors(status: status, **params)

        assert_equal %w[PrunedError], listed, "#{status} tab, #{params}"
        assert_old_row(group, at)
        assert_equal 1, group_tile(status)
      end
    end
  end

  test "an error resolved after its window has passed is found under the Resolved tab" do
    at = 3.hours.ago
    group = ingest("ForgottenError", at: at)

    visit_errors
    assert_equal %w[ForgottenError], listed, "the open error is on the default view"

    change_status(group, "resolved")
    visit_errors
    assert_empty listed
    resolved = css_select("main .tabs a").find { |a| a.text.strip == "Resolved" }
    get resolved["href"]

    assert_response :success
    assert_equal %w[ForgottenError], listed
    assert_old_row(group, at)
    assert_equal 1, group_tile("resolved")
  end

  test "listing old groups leaves the Overview and transaction panels limited to the window" do
    group = ingest("OldPanelError", at: 3.hours.ago)

    visit_errors
    assert_equal %w[OldPanelError], listed

    [ "/apps/#{@shop.to_param}",
      "/apps/#{@shop.to_param}/transaction?#{{ type: 'web', name: TX }.to_query}" ].each do |path|
      get path
      assert_response :success
      assert_empty css_select("main a[href*='/errors/#{group.fingerprint}']"), "#{path} must not list it"
    end
  end

  test "groups in the window come first by count, then the rest by newest last seen" do
    # Ingested in an order matching neither expected nor reverse order.
    ingest("TwoHoursError", at: 2.hours.ago)
    ingest("TenDaysError", at: 10.days.ago, count: 90)
    ingest("QuietNowError", at: 2.minutes.ago, count: 1)
    ingest("FiveHoursError", at: 5.hours.ago, count: 50)
    ingest("BusyNowError", at: 20.minutes.ago, count: 7)
    ingest("ThreeHoursError", at: 3.hours.ago, count: 70)
    # Older occurrences don't add to the count of a group in the window.
    ingest("QuietNowError", at: 4.hours.ago, count: 100)

    visit_errors

    assert_equal %w[BusyNowError QuietNowError TwoHoursError ThreeHoursError FiveHoursError TenDaysError], listed
    assert_equal %w[7 1 0 0 0 0], rows.map { |r| r["Count"].text.strip }
    assert_equal 6, group_tile("unresolved")
  end

  test "a group in a past window precedes groups seen more recently but outside it" do
    ingest("RecentError", at: 5.minutes.ago, count: 30)
    ingest("InWindowError", at: 60.hours.ago, count: 2)
    ingest("AncientError", at: 10.days.ago, count: 40)

    visit_errors(from: 3.days.ago.to_i, to: 2.days.ago.to_i)

    assert_equal %w[InWindowError RecentError AncientError], listed
    assert_equal %w[2 0 0], rows.map { |r| r["Count"].text.strip }
  end

  test "the tile counts the tab's groups in and outside the window, in this app only" do
    ingest("NowError", at: 5.minutes.ago)
    ingest("OldError", at: 3.hours.ago)
    ingest("PrunableError", at: 10.days.ago)
    change_status(ingest("DoneError", at: 3.hours.ago), "resolved")
    other = App.create!(name: "Other", api_key: "nf_other")
    ingest("ElsewhereError", at: 3.hours.ago, app: other)
    Maintenance.prune(Maintenance::RETENTION_DAYS.days.ago)

    visit_errors

    assert_equal %w[NowError OldError PrunableError], listed
    assert_equal 3, group_tile("unresolved")
  end

  test "exactly 200 groups are all listed, with nothing said to be left out" do
    seed(200)

    visit_errors

    assert_equal 200, listed.size
    assert_equal 200, group_tile("unresolved")
    assert_no_match NOT_SHOWN, page_notes
  end

  test "beyond 200 groups, those in the window and then the newest are listed and the rest are counted" do
    seed(204)
    ingest("NowSmallError", at: 5.minutes.ago, count: 1)
    ingest("NowBigError", at: 5.minutes.ago, count: 5)
    ingest("NowMidError", at: 5.minutes.ago, count: 3)

    visit_errors

    assert_equal %w[NowBigError NowMidError NowSmallError] + (1..197).map { |i| "Seeded#{i}Error" }, listed
    assert_equal 207, group_tile("unresolved")
    assert_says_not_shown 7
  end

  test "more than 200 groups in the window also says how many are not shown" do
    seed(203, in_window: true)

    visit_errors

    assert_equal 200, listed.size
    assert_equal 203, group_tile("unresolved")
    assert_says_not_shown 3
  end

  test "the tile and the not-shown number follow the status and the assignee filter" do
    seed(202, status: "resolved", assignee: @me)
    seed(9, status: "resolved", prefix: "Unassigned")
    seed(4, status: "ignored", prefix: "Ignored")

    visit_errors(status: "resolved", assigned: "me")
    assert_equal 200, listed.size
    assert_equal 202, group_tile("resolved")
    assert_says_not_shown 2

    visit_errors(status: "resolved")
    assert_equal 200, listed.size
    assert_equal 211, group_tile("resolved")
    assert_says_not_shown 11

    visit_errors(status: "ignored")
    assert_equal 4, listed.size
    assert_equal 4, group_tile("ignored")
    assert_no_match NOT_SHOWN, page_notes
  end

  test "an empty tab no longer speaks of the window" do
    STATUSES.each do |status|
      [ nil, "me" ].each do |assigned|
        visit_errors(status: status, assigned: assigned)

        text = css_select("main table tbody").text.squish
        assert_match(/\bno\b/i, text, "#{status} tab should still say it is empty")
        assert_no_match(/window/i, text)
      end
    end
  end

  private

  # One occurrence batch from the agent, dated +at+.
  def ingest(error_class, at:, count: 1, app: @shop)
    error = { tx_type: "web", tx: TX, class: error_class, message: "#{error_class} happened",
              backtrace: [ "app/models/#{error_class.underscore}.rb:3" ], count: count, last_at: at.to_f }
    bucket = { id: SecureRandom.uuid, ts: (at.to_i / 60) * 60, transactions: [], sql: [], errors: [ error ] }
    post "/api/v1/ingest", params: { v: 1, app: app.name, buckets: [ bucket ] }.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
    ErrorGroup.find_by!(app_id: app.id, error_class: error_class)
  end

  # Many groups written straight to the database. #1 was seen last, each next
  # one a minute earlier; without +in_window+ they have no rollups at all.
  def seed(number, status: "unresolved", assignee: nil, prefix: "Seeded", in_window: false)
    newest = in_window ? 5.minutes.ago : 2.hours.ago
    groups = (1..number).map do |i|
      seen = in_window ? newest : newest - i.minutes
      { app_id: @shop.id, fingerprint: "#{prefix.downcase}-#{i}", error_class: "#{prefix}#{i}Error", message: "boom",
        status: status, assignee_id: assignee&.id, total_count: 1, first_seen_at: seen, last_seen_at: seen }
    end
    ErrorGroup.insert_all!(groups)
    return unless in_window

    ErrorRollup.insert_all!(groups.map do |g|
      { app_id: @shop.id, ts: newest.beginning_of_minute, fingerprint: g[:fingerprint],
        tx_type: "web", tx_name: TX, count: 1 }
    end)
  end

  def errors_path = "/apps/#{@shop.to_param}/errors"

  def visit_errors(**params)
    get errors_path, params: params.compact
    assert_response :success
  end

  def change_status(group, status)
    return if group.reload.status == status

    patch "#{errors_path}/#{group.fingerprint}/status", params: { to: status }
    assert_response :see_other
  end

  def assign(group, user)
    patch "#{errors_path}/#{group.fingerprint}/assign", params: { assignee_id: user.id }
    assert_response :redirect
    assert_equal user.id, group.reload.assignee_id
  end

  # The list's rows that are error groups, each as { column heading => cell }.
  def rows
    table = css_select("main table").find { |t| t.css("thead th").any? { |th| th.text.strip == "Error" } }
    assert table, "no errors table"
    headings = table.css("thead th").map { |th| th.text.strip }
    table.css("tbody tr").select { |tr| tr.at_css("a[href*='/errors/']") }.map { |tr| headings.zip(tr.css("td")).to_h }
  end

  def listed = rows.map { |r| r["Error"].at_css("a").text.strip }

  def assert_old_row(group, at)
    row = rows.find { |r| r["Error"].at_css("a").text.strip == group.error_class }
    assert row, "#{group.error_class} is not listed on #{request.fullpath}"
    assert_equal "0", row["Count"].text.strip, "Count on #{request.fullpath}"
    assert_equal "#{ActionController::Base.helpers.time_ago_in_words(at)} ago", row["Last seen"].text.strip
    assert_match(/\A(\d+|–|—|-)\z/, row["Transactions"].text.strip, "Transactions should be a number or a dash")
  end

  def tile(label)
    found = css_select(".tile").find { |t| t.at_css(".label").text.strip == label }
    assert found, "no #{label.inspect} tile"
    found.at_css(".value").text.delete(",").to_i
  end

  def group_tile(status) = tile("#{status.capitalize} groups")

  # The page's own text: without the group rows, the tiles and the charts.
  def page_notes
    main = Nokogiri::HTML5(response.body).at_css("main")
    main.css("tr").each { |tr| tr.remove if tr.at_css("a[href*='/errors/']") }
    main.css(".tile, script, style, svg").remove
    main.text.squish
  end

  # The wording is free, but it must give the number that is left out.
  def assert_says_not_shown(number)
    n = "(?<![\\d,.])#{number}(?![\\d,.])"
    words = "(?:(?:not|n['’]t) (?:be(?:ing)? )?(?:shown|listed|displayed)|omitted|hidden|left out)"
    pattern = /#{n}(?: \w+){0,2} (?:more|older|other)\b|#{n}[^.!?]{0,60}?#{words}|#{words}[^.!?\d]{0,30}?#{n}/i
    assert_match pattern, page_notes, "#{request.fullpath} should say #{number} groups are not shown"
  end
end

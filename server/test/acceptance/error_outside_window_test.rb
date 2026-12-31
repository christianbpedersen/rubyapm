require "test_helper"

# An error page whose window has no occurrences says so, shows when the error
# was last seen, and links to a window that has it.
#
# The ticket fixes neither the message's wording nor its markup, so it is found
# as a link from the error page to itself (the range picker aside), inside a
# block that says there is nothing in this window.
class ErrorOutsideWindowTest < ActionDispatch::IntegrationTest
  # "No occurrences in this window", "None in the selected range",
  # "This error did not happen in the last hour", ...
  NONE_HERE = /(\b(no|none|nothing|zero|not)\b|n['’]t\b)[^.!?]*\b(window|range|period|last (\d+ ?)?(minutes?|hours?|days?|[mhd]\b))/i

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    sign_in
  end

  test "an error from search that last happened 3 hours ago says so and links to it" do
    at = 3.hours.ago
    group = ingest("MissingTaxRate", at: at, tx: "InvoiceExporter#perform")

    get "/apps/#{@shop.id}/search?q=MissingTaxRate"
    result = css_select("main a[href*='/errors/#{group.fingerprint}']").first
    assert result, "search doesn't list the error"
    get result["href"]

    assert_equal 0, in_window
    follow_to_last_occurrence(group, at, "InvoiceExporter#perform")
  end

  test "a last occurrence 10 days old, beyond the 7d preset, is linked from every preset" do
    at = 10.days.ago.beginning_of_hour + 47.minutes
    group = ingest("TenDayError", at: at, tx: "Orders#create")

    [ nil, "30m", "24h", "7d" ].each do |range|
      get error_path(group), params: { range: range }.compact
      assert_equal 0, in_window
      follow_to_last_occurrence(group, at, "Orders#create")
    end
  end

  test "the link works for a 10-day-old occurrence after compaction into hourly rows" do
    at = 10.days.ago.beginning_of_hour + 47.minutes
    group = ingest("CompactedError", at: at, tx: "Orders#create")
    compact

    get error_path(group)
    follow_to_last_occurrence(group, at, "Orders#create")
  end

  test "the link works for a last occurrence 45 days old, beyond the 31-day maximum window" do
    [ 0, 59 ].each do |minute|
      at = 45.days.ago.beginning_of_hour + minute.minutes
      group = ingest("Minute#{minute}Error", at: at, tx: "Reports#build")

      get error_path(group)
      follow_to_last_occurrence(group, at, "Reports#build")

      compact
      get error_path(group)
      follow_to_last_occurrence(group, at, "Reports#build")
    end
  end

  test "the link leads to the latest of several past occurrences, in this app" do
    ingest("RepeatError", at: 40.days.ago, tx: "Old#run")
    at = 10.days.ago
    group = ingest("RepeatError", at: at, tx: "Latest#run")
    # The same error still happening elsewhere must not steer this app's link.
    other = App.create!(name: "Other", api_key: "nf_other")
    twin = ingest("RepeatError", at: 2.minutes.ago, tx: "Elsewhere#run", app: other)
    assert_equal group.fingerprint, twin.fingerprint

    get error_path(group)
    assert_equal 0, in_window
    follow_to_last_occurrence(group, at, "Latest#run")
  end

  test "a selected window before the last occurrence also links to it" do
    at = 3.hours.ago
    group = ingest("LaterError", at: at, tx: "Orders#create")

    get error_path(group), params: { from: 3.days.ago.to_i, to: 2.days.ago.to_i }

    assert_equal 0, in_window
    follow_to_last_occurrence(group, at, "Orders#create")
  end

  test "only a window without occurrences gets the message" do
    old = 10.days.ago
    ingest("ComeAndGoError", at: old, tx: "Orders#create")
    ingest("ComeAndGoError", at: 3.hours.ago, tx: "Orders#create")
    group = ingest("ComeAndGoError", at: 10.minutes.ago, tx: "Orders#create")

    # Windows with occurrences: the default, a preset (which leaves out the
    # newest half hour or more, hence the 3-hour-old one), and one around the
    # old occurrence (although the error was seen again since).
    [ {}, { range: "24h" }, { from: (old - 1.hour).to_i, to: (old + 1.hour).to_i } ].each do |window|
      get error_path(group), params: window
      assert_operator in_window, :>, 0, "setup: #{window} should contain an occurrence"
      assert_no_message(group)
    end

    get error_path(group), params: { from: 5.days.ago.to_i, to: 4.days.ago.to_i }
    assert_equal 0, in_window
    assert_equal 1, self_links(group).size, "an empty window should get one link to the last occurrence"
  end

  private

  # Posts one occurrence, with its transaction and trace, dated +at+.
  def ingest(error_class, at:, tx:, app: @shop)
    bucket = {
      id: SecureRandom.uuid, ts: (at.to_i / 60) * 60, sql: [],
      transactions: [ { type: "web", name: tx, count: 1, total: 900.0, min: 900.0, max: 900.0, sumsq: 810_000.0,
                        errors: 1, apdex: [ 0, 0, 1 ], hist: { "31" => 1 } } ],
      errors: [ { tx_type: "web", tx: tx, class: error_class, message: "#{error_class} happened",
                  backtrace: [ "app/models/invoice.rb:3" ], count: 1, last_at: at.to_f } ]
    }
    trace = { ts: at.to_f, tx_type: "web", tx: tx, duration: 900.0, error: error_class }
    post "/api/v1/ingest", params: { v: 1, app: app.name, buckets: [ bucket ], traces: [ trace ] }.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
    ErrorGroup.find_by!(app_id: app.id, error_class: error_class)
  end

  def compact
    Compactor.run(logger: nil)
  end

  def error_path(group) = "/apps/#{group.app.to_param}/errors/#{group.fingerprint}"

  def in_window
    assert_response :success
    tile = css_select(".tile").find { |t| t.at_css(".label").text.strip == "In window" }
    assert tile, "no \"In window\" tile"
    tile.at_css(".value").text.delete(",").to_i
  end

  # Links from the error page to itself, other than the range picker's.
  def self_links(group)
    css_select("main a[href]").select do |a|
      next false if a.ancestors.any? { |n| n["class"].to_s.split.include?("range-picker") }

      URI.join("http://www.example.com#{request.path}", a["href"]).path == error_path(group)
    end
  end

  def assert_no_message(group)
    assert_empty self_links(group).map { |a| a["href"] }, "#{request.fullpath} has occurrences, so no link is expected"
    refute_match NONE_HERE, css_select("main .content").text.squish,
                 "#{request.fullpath} has occurrences, so it must not say there are none"
  end

  # Checks the message on the current page, follows its link and checks that
  # the page it leads to shows the occurrence made at +at+ by +tx+.
  def follow_to_last_occurrence(group, at, tx)
    assert_response :success
    from_page = request.fullpath
    links = self_links(group)
    assert_equal 1, links.size, "#{from_page} should have one link to this error in another window"

    # The message: the nearest block around the link that says there is
    # nothing here and when the error was last seen. The page's tiles already
    # show "Last seen", so a block that takes them in doesn't count.
    blocks = links.first.ancestors.select(&:element?).take_while { |n| n.at_css(".tile").nil? }
    none = blocks.find { |n| n.text.squish.match?(NONE_HERE) }
    assert none, "#{from_page} doesn't say, beside the link, that there are no occurrences in this window"
    assert blocks.any? { |n| n.text.squish.match?(NONE_HERE) && n.to_html.match?(last_seen(at)) },
           "the message on #{from_page} doesn't show when the error was last seen: #{blocks.last.text.squish}"

    target = URI.join("http://www.example.com#{request.path}", links.first["href"])
    get target.request_uri

    assert_operator in_window, :>, 0, "#{target.request_uri}, linked from #{from_page}, has no occurrences"
    panel = css_select(".panel").find { |p| p.at_css("h2")&.text&.strip == "Transactions" }
    assert panel, "no Transactions panel"
    listed = panel.at_css("table").css("a").map { |a| a.text.strip }
    assert_includes listed, tx, "Transactions on #{target.request_uri}"
    assert_no_message(group)
  end

  # How +at+ may be written: relative ("3 days ago", "3d ago") or as a date.
  def last_seen(at)
    t = at.utc
    relative = ActionController::Base.helpers.time_ago_in_words(at)
    short = [ [ 1.day, "d" ], [ 1.hour, "h" ] ].filter_map do |unit, letter|
      n = ((Time.now - at) / unit).round
      "#{n}#{letter} ago" if n.positive?
    end
    dates = %w[%Y-%m-%d %b\ %-d %B\ %-d %-d\ %b %-d\ %B].map { |f| t.strftime(f) }
    Regexp.new("(?:#{[ "#{relative} ago", *short, *dates ].map { |s| Regexp.escape(s) }.join('|')})(?!\\d)")
  end
end

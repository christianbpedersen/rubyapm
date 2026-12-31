require "test_helper"

# Each error event has its own page.
#
# The ticket names no URL for that page, so these tests reach it the way a person
# does: from the event list on the group page, then by the "Older" and "Newer"
# links. Events arrive through the ingest API as documented in PROTOCOL.md; the
# host is the document's "host".
class ErrorEventPageTest < ActionDispatch::IntegrationTest
  Occurrence = Struct.new(:number, :at, :klass, :message, :tx_type, :tx, :host, :uri, :handled, keyword_init: true) do
    def clock = at.utc.strftime("%H:%M")
  end

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    @other = App.create!(name: "Blog", api_key: "nf_blog")
    # One minute per event, all inside the default one hour window.
    @base = Time.at((Time.now.to_i / 60 - 40) * 60 + 7).utc
    sign_in
  end

  # --- the group page -------------------------------------------------------

  test "the group page lists the 20 latest events with time, transaction and host" do
    events = (1..23).map { |n| occurrence(n) }
    ingest(*events.shuffle(random: Random.new(1)))

    get group_path
    assert_response :success
    events.last(20).each do |e|
      assert_includes page_text, e.host, "event #{e.number} is one of the 20 latest"
      row = row_for(e, events)
      assert_includes text_of(row), e.tx, "event #{e.number}'s entry shows its transaction"
      assert_includes row.to_html, e.clock, "event #{e.number}'s entry shows its time"
    end
    events.first(3).each { |e| refute_includes page_text, e.host, "event #{e.number} is older than the 20 latest" }
  end

  test "each listed event links to its own event page" do
    events = (1..20).map { |n| occurrence(n) }
    ingest(*events)

    paths = events.map { |e| event_path_from_group(e, events) }

    assert_equal 20, paths.uniq.size
  end

  test "the group page does not list events of other groups or other apps" do
    mine = [occurrence(1), occurrence(2)]
    ingest(*mine)
    ingest(occurrence(3, klass: "RefundFailed"))
    ingest(occurrence(4), app: @other)

    get group_path
    mine.each { |e| event_path_from_group(e, mine) }
    refute_includes page_text, "web-n03"
    refute_includes page_text, "web-n04"
  end

  # --- the event page -------------------------------------------------------

  test "the event page shows class, message, time, host, transaction and URI of that event" do
    events = [occurrence(1), occurrence(2), occurrence(3)]
    ingest(*events)

    events.each do |e|
      get event_path_from_group(e, events)
      assert_response :success
      [e.klass, e.message, e.host, e.tx, e.uri].each { |value| assert_includes page_text, value }
      assert_includes response.body, e.clock
      (events - [e]).each do |sibling|
        refute_includes page_text, sibling.message
        refute_includes page_text, sibling.uri
      end
    end
  end

  test "the event page shows that event's own handled value" do
    caught = occurrence(1, handled: true)
    uncaught = occurrence(2, handled: false)
    ingest(caught, uncaught)
    not_handled = /unhandled|not handled|handled\W+(no|false)\b/i

    get event_path_from_group(caught, [caught, uncaught])
    assert_match(/\bhandled\b/i, page_text)
    refute_match not_handled, page_text

    get event_path_from_group(uncaught, [caught, uncaught])
    assert_match not_handled, page_text
  end

  test "a job event without a URI has a page too" do
    events = [occurrence(1, tx_type: "job", tx: "ReceiptJob", uri: nil), occurrence(2)]
    ingest(*events)

    get event_path_from_group(events.first, events)

    assert_response :success
    assert_includes page_text, "ReceiptJob"
    assert_includes page_text, events.first.message
  end

  test "HTML in event values is escaped on the group and event pages" do
    nasty = occurrence(1, klass: "<x-class>Boom</x-class>", message: "<x-message onclick=alert(1)>declined</x-message>",
                          tx: "<x-tx>Orders</x-tx>", host: "<x-host>web</x-host>", uri: "/o?q=\"><x-uri></x-uri>")
    other = occurrence(2, klass: nasty.klass, message: nasty.message)
    ingest(nasty, other)
    injected = "x-class, x-message, x-tx, x-host, x-uri"

    get group_path(nasty.klass)
    assert_response :success
    assert_select injected, 0
    assert_includes page_text, nasty.tx
    assert_includes page_text, nasty.host

    path = links_in(row_for(nasty, [nasty, other])).find do |href|
      get href
      response.successful? && page_text.include?(nasty.uri)
    end
    assert path, "the event's entry should link to its event page"
    assert_select injected, 0
    [nasty.klass, nasty.message, nasty.tx, nasty.host, nasty.uri].each { |value| assert_includes page_text, value }
  end

  # --- older / newer --------------------------------------------------------

  test "Older and Newer step through all of the group's events in time order" do
    events = (1..23).map { |n| occurrence(n) }
    ingest(*events.shuffle(random: Random.new(2)))
    # Neighbours in time that belong elsewhere must be stepped over.
    ingest(occurrence(31, klass: "RefundFailed", at: events[11].at + 5))
    ingest(occurrence(32, at: events[11].at + 10), app: @other)

    get event_path_from_group(events.last, events)
    assert_nil step_link("newer"), "the newest event has nothing newer"

    events.reverse.drop(1).each do |expected|
      follow_step("older")
      assert_equal expected.number, shown_event(events).number
    end
    assert_nil step_link("older"), "the oldest event has nothing older"

    events.drop(1).each do |expected|
      follow_step("newer")
      assert_equal expected.number, shown_event(events).number
    end
    assert_nil step_link("newer")
  end

  test "events sharing a timestamp are each visited once" do
    events = (1..4).map { |n| occurrence(n, at: @base) }
    ingest(*events)

    get event_path_from_group(events.first, events)
    # Walk to one end, then count everything on the way back.
    events.size.times { step_link("newer") ? follow_step("newer") : break }
    seen = [shown_event(events).number]
    events.size.times do
      break unless step_link("older")
      follow_step("older")
      seen << shown_event(events).number
    end

    assert_equal [1, 2, 3, 4], seen.sort
  end

  # --- other apps -----------------------------------------------------------

  test "an event id from another app returns 404" do
    events = [occurrence(1), occurrence(2)]
    ingest(*events)
    # The other app has the very same group, so only the event id is foreign.
    ingest(occurrence(3), app: @other)
    assert_equal ErrorGroup.find_by!(app_id: @shop.id).fingerprint, ErrorGroup.find_by!(app_id: @other.id).fingerprint

    path = event_path_from_group(events.first, events)
    get path
    assert_response :success

    foreign = path.sub("/apps/#{@shop.to_param}/", "/apps/#{@other.to_param}/")
    refute_equal path, foreign, "the event page belongs under /apps/:app"
    get foreign
    assert_response :not_found
    refute_includes response.body, events.first.message
  end

  private

  def occurrence(number, **overrides)
    Occurrence.new(**{
      number: number, at: @base + number * 60, klass: "PaymentFailed",
      # The digits are normalized away, so these all group together.
      message: "card declined for order #{1000 + number}",
      tx_type: "web", tx: format("Orders#step%02d", number), host: format("web-n%02d", number),
      uri: "/orders/#{5000 + number}/pay", handled: false
    }.merge(overrides))
  end

  # One document per event, as each host's agent would send it.
  def ingest(*occurrences, app: @shop)
    occurrences.each do |o|
      error = { "tx_type" => o.tx_type, "tx" => o.tx, "class" => o.klass, "message" => o.message,
                "backtrace" => [ "app/models/payment.rb:12:in `charge'" ], "handled" => o.handled, "uri" => o.uri }
      event = error.merge("id" => SecureRandom.hex(16), "ts" => o.at.to_f)
      document = {
        "v" => 1, "app" => app.name, "host" => o.host, "pid" => 1, "sent_at" => Time.now.to_f,
        "buckets" => [ { "ts" => o.at.to_i / 60 * 60, "errors" => [ error.merge("count" => 1, "last_at" => o.at.to_f) ],
                         "events" => [ event ] } ]
      }
      post "/api/v1/ingest", params: document.to_json,
                             headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
      assert_response :accepted
    end
  end

  def group_path(klass = "PaymentFailed", app: @shop)
    "/apps/#{app.to_param}/errors/#{ErrorGroup.find_by!(app_id: app.id, error_class: klass).fingerprint}"
  end

  # Visible text of the current page, one space between elements.
  def text_of(node) = node.xpath(".//text()[not(ancestor::script) and not(ancestor::style)]").map(&:text).join(" ").squish
  def page_text = text_of(Nokogiri::HTML5(response.body).at("body"))

  # The group page's entry for one event: the largest element around its host
  # that mentions no other event's host (a table row, list item or the like).
  def row_for(occurrence, all)
    others = all.map(&:host) - [ occurrence.host ]
    node = Nokogiri::HTML5(response.body).at("body")
                   .xpath(".//text()[not(ancestor::script)]").find { |t| t.text.include?(occurrence.host) }&.parent
    assert node, "expected the group page to list the event on #{occurrence.host}"
    node = node.parent while node.name != "body" && others.none? { |host| node.parent.text.include?(host) }
    node
  end

  def links_in(node)
    anchors = node.css("a[href]").to_a
    anchors << node if node.name == "a" && node["href"]
    anchors.map { |a| a["href"] }
  end

  # Loads the group page and returns the path its entry for +occurrence+ links
  # to for the event itself (the entry may link elsewhere too).
  def event_path_from_group(occurrence, all)
    group = group_path(occurrence.klass)
    get group
    assert_response :success
    candidates = links_in(row_for(occurrence, all)).reject { |href| href.split("?").first == group }
    path = candidates.find do |href|
      get href
      response.successful? && page_text.include?(occurrence.message)
    end
    assert path, "expected the entry for event #{occurrence.number} to link to its event page (links: #{candidates})"
    path
  end

  def step_link(direction)
    css_select("a[href]").find do |a|
      next false if a["href"].start_with?("#")

      [ a.text, a["aria-label"], a["title"] ].any? { |label| label.to_s.match?(/\b#{direction}\b/i) }
    end
  end

  def follow_step(direction)
    link = step_link(direction)
    assert link, "expected an #{direction.capitalize} link on #{path}"
    get link["href"]
    assert_response :success
  end

  def shown_event(all)
    text = page_text
    shown = all.select { |o| text.include?(o.message) }
    assert_equal 1, shown.size, "an event page shows exactly one event"
    shown.first
  end
end

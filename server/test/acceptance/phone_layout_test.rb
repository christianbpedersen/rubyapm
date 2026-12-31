require "application_system_test_case"
require "ruby_apm"

# Acceptance: error and incident pages fit a phone screen.
#
# Chrome is emulating a 390 px wide phone. Data arrives the way it does in
# production: the agent's payload, posted to the ingest API, with the long class
# names, paths and URIs a real app produces.
class PhoneLayoutTest < ApplicationSystemTestCase
  include AgentHelpers

  WIDTH = 390
  PASSWORD = "correct horse battery staple"
  USER_NAME = "Alexandra Montgomery-Hollingsworth"

  TX = "Api::V1::Admin::SubscriptionInvoicesController#regenerate_pdf"
  ERROR_CLASS = "ActiveRecord::StatementInvalid"
  SOURCE_PATH = "/var/www/shop/releases/20261231093000/app/services/billing/subscription_invoice_renewal_service.rb"
  MESSAGE = "PG::UndefinedColumn: column subscription_invoices.renewal_reference does not exist in #{SOURCE_PATH}"
  URI_PATH = "/api/v1/admin/subscription_invoices/regenerate_pdf?signature=#{'a1b2c3d4' * 8}"

  setup do
    RubyAPM.reset!
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.trace_threshold = 0
    RubyAPM.config.slow_query_threshold = 50
    @app = App.create!(name: "Shop", api_key: "nf_test")
    User.create!(email: "admin@example.com", name: USER_NAME, role: "admin", password: PASSWORD)
    seed
    emulate_phone
    log_in
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride")
  end

  # --- each page: no sideways scroll, header on screen, tables reachable -----

  test "the Errors list fits a phone screen" do
    visit app_errors_path(@app)
    assert_selector "h1", text: "Errors"

    assert_phone_page
  end

  test "one error's page fits a phone screen" do
    visit app_error_path(@app, @group.fingerprint)
    assert_selector "h1", text: ERROR_CLASS

    assert_phone_page
    assert_readable "h1", ".page-head .sub", ".content pre"
  end

  test "one error event's page fits a phone screen" do
    visit event_app_error_path(@app, @group.fingerprint, @event.event_id)
    assert_selector "h1", text: ERROR_CLASS
    assert_selector "dd", text: URI_PATH

    assert_phone_page tables: false # this page has no table
    assert_readable "h1", ".page-head .sub", ".content dt", ".content dd"
  end

  test "the Overview fits a phone screen" do
    visit app_path(@app)
    assert_selector "h1", text: "Overview"

    assert_phone_page
  end

  test "a transaction page fits a phone screen" do
    visit app_transaction_path(@app, type: "web", name: TX)
    assert_selector "h1", text: TX

    assert_phone_page
  end

  test "a trace page fits a phone screen" do
    visit app_trace_path(@app, @trace)
    assert_selector ".waterfall"

    # Traces do not auto-refresh, so there is no live toggle here.
    assert_phone_page live: false
  end

  # A time range zoomed from a chart adds a pill to the header, as in an alert
  # link to the moment something broke.
  test "an alert link zoomed to a time range keeps every header control on screen" do
    visit app_path(@app, from: 30.minutes.ago.to_i, to: 1.minute.from_now.to_i)
    assert_selector "header a.zoomed"

    assert_header_on_screen
    assert_on_screen find("header a.zoomed"), "zoomed time range"
    assert_no_page_scroll
  end

  # --- wide tables -----------------------------------------------------------

  test "every column of the Errors list can be reached and still sorts" do
    visit app_errors_path(@app)
    headers = [ "Error", "Assignee", "Count", "Transactions", "First seen", "Last seen" ]
    assert_equal headers.map(&:downcase), all(".content table thead th").map { |th| th.text.strip.downcase },
                 "no column may be hidden or dropped"

    assert_no_page_scroll
    assert_tables_reachable

    assert_selector "th.sortable", text: /count/i
    count = find(".content table thead th", text: /count/i)
    # Bring the column into view by scrolling its panel only, then tap it.
    execute_script("arguments[0].scrollIntoView({ block: 'center', inline: 'nearest' })", count)
    assert_equal 0, evaluate_script("window.scrollX"), "reaching Count must not pan the page"
    assert_on_screen count, "Count header"

    count.click
    assert_selector "th.sorted-desc", text: /count/i
    assert_equal [ 3, 1 ], count_column
    find(".content table thead th", text: /count/i).click
    assert_selector "th.sorted-asc", text: /count/i
    assert_equal [ 1, 3 ], count_column
  end

  private

  # --- data ------------------------------------------------------------------

  def seed
    3.times { request(error: error(ActiveRecord::StatementInvalid, MESSAGE)) }
    request(error: error(ArgumentError, "invalid renewal reference"))
    ingest

    @group = ErrorGroup.find_by!(app_id: @app.id, error_class: ERROR_CLASS)
    @group.update!(assignee: User.find_by!(email: "admin@example.com"))
    @event = ErrorEvent.where(app_id: @app.id).to_a.find { |e| e.data["class"] == ERROR_CLASS }
    @trace = Trace.where(app_id: @app.id).order(duration: :desc).first
    assert @event, "the agent sent an error event"
    assert @trace, "the agent sent a trace"
  end

  # One slow web request with repeated slow SQL, an outbound call and a custom
  # segment, ending in +error+.
  def request(error:)
    txn = RubyAPM::Transaction.new(type: :web, name: TX, uri: URI_PATH)
    RubyAPM::Transaction.current = txn
    txn.start_segment("Controller/#{TX}", :controller, :c)
    statement = RubyAPM::SqlObfuscator.call(
      "SELECT subscription_invoices.* FROM subscription_invoices WHERE subscription_invoices.status = 'open'"
    )
    12.times do
      segment = txn.start_segment("Database/#{statement.table}/#{statement.operation.downcase}", :database, :q)
      segment.attrs = { "sql" => statement.sql, "key" => statement.key }
      backdate(segment, 120)
      txn.finish_segment(:q)
      txn.record_sql(statement, 120, "#{SOURCE_PATH}:128")
    end
    txn.record_slow_query(key: statement.key, sql: statement.sql, operation: statement.operation, table: statement.table,
                          duration: 120, ts: Time.now.to_f, location: "#{SOURCE_PATH}:128",
                          backtrace: [ "#{SOURCE_PATH}:128" ], explain: nil)
    [ [ "External/payments.eu-central-1.internal.example.com/GET", :external ],
      [ "Custom/Billing::SubscriptionInvoiceRenewalService#regenerate_pdf", :custom ] ].each do |name, category|
      segment = txn.start_segment(name, category, category)
      backdate(segment, 30)
      txn.finish_segment(category)
    end
    backdate(txn.root, 1_850)
    txn.error = error
    RubyAPM::Transaction.current = nil
    txn.finish
    RubyAPM.aggregator.record(txn)
  end

  def error(klass, message)
    klass.new(message).tap { |e| e.set_backtrace([ "#{SOURCE_PATH}:128:in `regenerate_pdf'" ]) }
  end

  def ingest
    body = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |b| body = b; true }
    reporter.flush

    session = ActionDispatch::Integration::Session.new(Rails.application)
    session.post "/api/v1/ingest", params: body, headers: {
      "Content-Type" => "application/msgpack", "Content-Encoding" => "gzip", "Authorization" => "Bearer nf_test"
    }
    assert_equal 202, session.response.status
  end

  # --- browser ---------------------------------------------------------------

  def emulate_phone
    page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride",
                                    width: WIDTH, height: 844, deviceScaleFactor: 1, mobile: true)
  end

  def log_in
    visit login_path
    find("input[name=email]").set("admin@example.com")
    find("input[name=password]").set(PASSWORD)
    find("form [type=submit]").click
    assert_current_path root_path
    assert_equal WIDTH, evaluate_script("document.documentElement.clientWidth"), "the browser is not phone sized"
  end

  def count_column
    all(".content table tbody tr").map { |tr| tr.all("td")[2].text.to_i }
  end

  # --- assertions ------------------------------------------------------------

  def assert_phone_page(live: true, tables: true)
    assert_no_page_scroll
    assert_header_on_screen(live: live)
    assert_tables_reachable if tables
    # Scrolling tables must not have widened the page.
    assert_no_page_scroll
  end

  def assert_no_page_scroll
    width = evaluate_script("document.documentElement.scrollWidth")
    assert_operator width, :<=, WIDTH, "the page is #{width} px wide in a #{WIDTH} px viewport"
  end

  def assert_header_on_screen(live: true)
    execute_script("window.scrollTo(0, 0)")
    within "header" do
      assert_on_screen find("button", text: /Live|Paused/), "live toggle" if live
      Metrics::RANGES.each_key { |range| assert_on_screen find_link(range, exact: true), "time range #{range}" }
      assert_on_screen find_link("API", exact: true), "API"
      assert_on_screen find_link("Users", exact: true), "Users"
      assert_on_screen find_link(title: "Account, API tokens"), "account"
      assert_on_screen find("button[aria-label='Toggle dark mode']"), "theme toggle"
    end
  end

  # Fully inside the screen, and not clipped or covered: the middle and both
  # sides of the control are what a finger would hit.
  def assert_on_screen(element, label)
    result = evaluate_script(<<~JS, element)
      (function (el) {
        const r = el.getBoundingClientRect()
        const y = r.top + r.height / 2
        const hit = [r.left + 2, r.left + r.width / 2, r.right - 2].every((x) => el.contains(document.elementFromPoint(x, y)))
        return { left: r.left, right: r.right, width: r.width, hit: hit }
      })(arguments[0])
    JS
    where = "#{label} spans #{result['left'].round}..#{result['right'].round} px"
    assert_operator result["width"], :>, 0, "#{label} has no width"
    assert_operator result["left"], :>=, -0.5, where
    assert_operator result["right"], :<=, WIDTH + 0.5, where
    assert result["hit"], "#{where} but is clipped or covered"
  end

  # Both edges of every cell of every table can be brought on screen by
  # scrolling inside the table's panel, without moving the page.
  def assert_tables_reachable
    assert_selector ".content table"
    unreachable = evaluate_script(<<~JS)
      (function () {
        const failures = []
        document.querySelectorAll(".content table").forEach((table, t) => {
          const panel = table.closest(".panel")
          if (!panel) { failures.push(`table ${t} is not in a panel`); return }
          const ancestors = []
          for (let a = table.parentElement; a && a !== document.body; a = a.parentElement) ancestors.push(a)
          const style = (a) => getComputedStyle(a).overflowX
          const scrollers = ancestors.filter((a) => panel.contains(a) && ["auto", "scroll"].includes(style(a)))
          const before = scrollers.map((a) => a.scrollLeft)

          for (const row of table.rows) {
            for (const cell of row.cells) {
              const name = `table ${t} (${table.rows[0].textContent.replace(/\s+/g, " ").trim().slice(0, 50)}), ` +
                `row ${row.rowIndex}, column ${cell.cellIndex}`
              if (cell.getBoundingClientRect().width === 0) { failures.push(`${name} is hidden`); continue }
              for (const side of ["left", "right"]) {
                const edge = () => {
                  const r = cell.getBoundingClientRect()
                  return side === "left" ? r.left + 1 : r.right - 1
                }
                for (const s of scrollers) {
                  const min = s.getBoundingClientRect().left + s.clientLeft
                  const max = min + s.clientWidth
                  if (edge() < min) s.scrollLeft += Math.floor(edge() - min) - 1
                  if (edge() > max) s.scrollLeft += Math.ceil(edge() - max) + 1
                }
                const x = edge()
                const inside = (el) => {
                  const r = el.getBoundingClientRect()
                  return x >= r.left - 0.5 && x <= r.right + 0.5
                }
                const clipped = ancestors.some((a) => style(a) !== "visible" && !inside(a))
                if (x < 0 || x > #{WIDTH} || !inside(panel) || clipped) {
                  failures.push(`${name}: ${side} edge stays at ${Math.round(x)} px`)
                }
              }
            }
          }
          scrollers.forEach((a, i) => (a.scrollLeft = before[i]))
        })
        return failures
      })()
    JS
    assert_empty unreachable.first(8), "#{unreachable.size} table cell edges cannot be reached inside their panel"
  end

  # The text is on screen (or inside something that scrolls), not merely cut off
  # so that the page stops scrolling.
  def assert_readable(*selectors)
    selectors.each do |selector|
      assert_selector selector
      cut = evaluate_script(<<~JS, selector)
        (function (selector) {
          const cut = []
          document.querySelectorAll(selector).forEach((el) => {
            const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT)
            for (let node = walker.nextNode(); node; node = walker.nextNode()) {
              if (!node.textContent.trim()) continue
              const range = document.createRange()
              range.selectNodeContents(node)
              const boxes = []
              let scrolls = false
              for (let a = node.parentElement; a && a !== document.body; a = a.parentElement) {
                const overflow = getComputedStyle(a).overflowX
                if (["auto", "scroll"].includes(overflow) && a.scrollWidth > a.clientWidth) { scrolls = true; break }
                if (overflow !== "visible") boxes.push(a.getBoundingClientRect())
              }
              if (scrolls) continue
              const off = [...range.getClientRects()].some((r) => r.width > 1 &&
                (r.left < -0.5 || r.right > #{WIDTH} + 0.5 || boxes.some((b) => r.left < b.left - 0.5 || r.right > b.right + 0.5)))
              if (off) cut.push(node.textContent.trim().slice(0, 60))
            }
          })
          return cut
        })(arguments[0])
      JS
      assert_empty cut, "text in #{selector} is cut off at #{WIDTH} px"
    end
  end
end

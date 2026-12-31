require "test_helper"
require "ruby_apm"

# The event page shows the event's "frames": in-app ones highlighted, each run
# of library frames folded into one expandable "N library frames" row.
class ErrorFramesPageTest < ActionDispatch::IntegrationTest
  class OrderFailed < StandardError; end

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_test")
    sign_in
  end

  teardown { RubyAPM.reset! }

  # --- ingesting hand-built events ------------------------------------------

  def app_frame(filename, lineno, function) =
    { "filename" => filename, "lineno" => lineno, "function" => function, "in_app" => true }

  def lib_frame(filename, lineno, function) =
    { "filename" => filename, "lineno" => lineno, "function" => function, "in_app" => false }

  # Innermost first: library runs of 2, 3 and 1 around three app frames.
  def mixed_frames
    [
      lib_frame("pg-1.5.0/lib/pg/connection.rb", 801, "exec_params"),
      lib_frame("activerecord-8.0.5/lib/active_record/statements.rb", 802, "raw_execute"),
      app_frame("app/models/order.rb", 811, "total"),
      lib_frame("activesupport-8.0.5/lib/active_support/callbacks.rb", 803, "run_callbacks"),
      lib_frame("actionpack-8.0.5/lib/abstract_controller/base.rb", 804, "process_action"),
      lib_frame("actionview-8.0.5/lib/action_view/rendering.rb", 805, "<main>"),
      app_frame("app/controllers/orders_controller.rb", 812, "create"),
      app_frame("app/middleware/tenant.rb", 813, "call"),
      lib_frame("puma-6.4.0/lib/puma/thread_pool.rb", 806, "spawn_thread")
    ]
  end

  # Returns the path of the event's page.
  def ingest(frames)
    at = Time.current.to_f
    common = { "tx_type" => "web", "tx" => "Orders#create", "class" => "PaymentFailed", "message" => "card declined",
               "backtrace" => ["app/models/order.rb:811"], "uri" => "/orders", "handled" => false }
    id = SecureRandom.hex(16)
    doc = { "v" => 1, "agent" => "0.2.8", "app" => "Shop", "host" => "web-1", "pid" => 1,
            "buckets" => [{ "id" => SecureRandom.uuid, "ts" => at.to_i / 60 * 60,
                            "errors" => [common.merge("count" => 1, "last_at" => at)],
                            "events" => [common.merge("id" => id, "ts" => at, "frames" => frames)] }] }
    post "/api/v1/ingest", params: doc.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer nf_test" }
    assert_response :accepted
    event_path(id)
  end

  def event_path(id)
    group = ErrorGroup.find_by!(app_id: @shop.id)
    "/apps/#{@shop.id}/errors/#{group.fingerprint}/events/#{id}"
  end

  # --- reading the page -----------------------------------------------------

  def visit(path)
    get path
    assert_response :success
    @main = Nokogiri::HTML5(response.body).at_css("main")
  end

  def squish(node) = node.text.gsub(/\s+/, " ").strip

  # The outermost element holding this frame's file and no other frame's.
  def row_of(frame, frames)
    others = frames.map { |f| f["filename"] } - [frame["filename"]]
    row = @main.css("*").find do |node|
      text = node.text
      text.include?(frame["filename"]) && others.none? { |o| text.include?(o) }
    end
    assert row, "no element shows the frame #{frame['filename']} on its own"
    row
  end

  def folds
    @main.css("details").select { |d| d.at_css("summary")&.text.to_s.match?(/\blibrary frames?\b/i) }
  end

  def fold_of(node) = folds.find { |d| node == d || node.ancestors.include?(d) || d.ancestors.include?(node) }

  # What could make a row look different: classes, styles, data attributes and
  # emphasis tags on the row, inside it or around it.
  def marks(row)
    nodes = [row, *row.css("*"), *row.ancestors.take_while { |a| a != @main }]
    nodes.flat_map do |n|
      attrs = n.attributes.values.select { |a| a.name.start_with?("data-") || a.name == "style" }
      n["class"].to_s.split + attrs.map { |a| "#{a.name}=#{a.value}" } + (%w[strong b mark em].include?(n.name) ? [n.name] : [])
    end.uniq
  end

  # --- tests ------------------------------------------------------------------

  test "the event page shows every frame with its file, line and function, innermost first" do
    frames = mixed_frames
    visit ingest(frames)

    frames.each do |f|
      text = squish(row_of(f, frames))
      assert_includes text, f["filename"]
      assert_match(/(?<!\d)#{f['lineno']}(?!\d)/, text)
      assert_includes text, f["function"]
    end
    positions = frames.map { |f| @main.text.index(f["filename"]) }
    assert_equal positions.sort, positions, "frames are listed innermost first"
  end

  test "each run of library frames is folded into one expandable N library frames row" do
    frames = mixed_frames
    visit ingest(frames)

    assert_equal 3, folds.size, "one row for each run of library frames"
    assert_equal [2, 3, 1], folds.map { |d| squish(d.at_css("summary"))[/(\d+) library frames?/i, 1].to_i }
    assert folds.none? { |d| d.key?("open") }, "library frames start folded"

    runs = frames.chunk { |f| f["in_app"] }.reject(&:first).map(&:last)
    runs.zip(folds).each do |run, fold|
      run.each { |f| assert_includes fold.text, f["filename"] }
      (frames - run).each { |f| refute_includes fold.text, f["filename"] }
    end
  end

  test "in-app frames are not folded and are highlighted" do
    frames = mixed_frames
    visit ingest(frames)

    app, lib = frames.partition { |f| f["in_app"] }
    app.each do |f|
      row = row_of(f, frames)
      assert_nil fold_of(row), "#{f['filename']} must be visible without expanding anything"
    end
    common = app.map { |f| marks(row_of(f, frames)) }.reduce(:&)
    library = lib.flat_map { |f| marks(row_of(f, frames)) }
    refute_empty common - library, "nothing sets in-app frames apart from library frames"
  end

  test "a stack of only app frames has no library row" do
    frames = [app_frame("app/models/order.rb", 1, "total"), app_frame("app/jobs/receipt_job.rb", 2, "perform")]
    visit ingest(frames)

    frames.each { |f| assert_includes @main.text, f["filename"] }
    assert_empty folds
    refute_match(/library frames?/i, @main.text)
  end

  test "a stack of only library frames is one folded row" do
    frames = (1..7).map { |i| lib_frame("gem#{i}-1.0.0/lib/gem#{i}.rb", i, "call") }
    visit ingest(frames)

    assert_equal 1, folds.size
    assert_match(/\b7 library frames\b/i, squish(folds.first.at_css("summary")))
    frames.each { |f| assert_includes folds.first.text, f["filename"] }
  end

  test "frame values are escaped" do
    frames = [app_frame("app/<x-file>.rb", 5, "<x-function>"), lib_frame("g-1.0/lib/<x-lib>.rb", 6, "<main>")]
    visit ingest(frames)

    assert_select "x-file, x-function, x-lib, main main", 0
    frames.each do |f|
      assert_includes @main.text, f["filename"]
      assert_includes @main.text, f["function"]
    end
  end

  # --- end to end with the real agent -----------------------------------------

  def start_agent
    RubyAPM.reset!
    RubyAPM.config.enabled = true
    RubyAPM.config.api_key = "nf_test"
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.endpoint = "http://127.0.0.1:1" # nothing leaves the test
    RubyAPM.config.flush_interval = 3_600          # only the test flushes
    RubyAPM.start!
  end

  # Captures +error+, delivers the agent's document and returns the stored event.
  def report(error)
    RubyAPM.capture_exception(error)
    body = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |b| body = b; true }
    reporter.flush
    refute_nil body, "the agent sent nothing"
    post "/api/v1/ingest", params: body, headers: {
      "Content-Type" => "application/msgpack", "Content-Encoding" => "gzip", "Authorization" => "Bearer nf_test"
    }
    assert_response :accepted
    ErrorEvent.find_by!(app_id: @shop.id)
  end

  test "a raised exception reaches its event page with app and gem frames" do
    start_agent
    error = assert_raises(OrderFailed) do
      ActiveSupport::Notifications.instrument("frames.test") { raise OrderFailed, "boom" }
    end
    event = report(error)
    frames = event.data["frames"]
    assert_kind_of Array, frames, "the stored event has no frames"

    here = "test/acceptance/error_frames_page_test.rb"
    assert_equal [here, true], frames.first.values_at("filename", "in_app")
    gem_file = "activesupport-#{ActiveSupport.version}/lib/active_support/notifications"
    library = frames.find { |f| f["filename"].start_with?(gem_file) }
    assert library, "no frame starts at the activesupport gem directory: #{frames.first(5)}"
    assert_equal false, library["in_app"]

    visit event_path(event.event_id)
    assert_includes @main.text, here
    assert folds.any? { |d| d.text.include?(library["filename"]) }, "the gem frame is in a library row"
  end

  test "the event page says how many frames were dropped from a very deep stack" do
    start_agent
    error = OrderFailed.new("too deep")
    error.set_backtrace((1..337).map { |i| "#{Rails.root}/app/models/deep.rb:#{10_000 + i}:in `level'" })
    event = report(error)
    assert_equal 100, Array(event.data["frames"]).size

    visit event_path(event.event_id)
    text = squish(@main)
    %w[10001 10050 10288 10337].each { |line| assert_includes text, line }
    %w[10051 10287].each { |line| refute_includes text, line }
    dropped = "(dropped|omitted|not shown|truncated|skipped|hidden|left out)"
    assert_match(/(?<!\d)237(?!\d)[^.]{0,40}#{dropped}|#{dropped}[^.\d]{0,40}237(?!\d)/i, text)
  end
end

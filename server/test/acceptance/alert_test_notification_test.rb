require "test_helper"
require "socket"

# Ticket 055: a developer can send a test notification and see whether the
# alert will reach them.
#
# The ticket names the action ("Send test") but no route, so these tests find
# that control on the policy's edit page (or its row on the Alerts page) and
# submit it the way a browser would.
class AlertTestNotificationTest < ActionDispatch::IntegrationTest
  LABEL = "Send test"
  SECRET = "T000/B000/s3cr3t-hook-token"
  REPLY_BODY = "upstream-internal-detail"
  NETWORK_DETAIL = /refused|ECONN|Errno|Net::|SocketError|timed?[ -]?out|execution expired|#{REPLY_BODY}|s3cr3t/i
  DELIVERED = /\bdelivered\b/i
  FAILED = /delivery failed/i

  # Records every request. Answers with +status+, or never if +status+ is nil.
  class Receiver
    Hit = Struct.new(:verb, :path, :headers, :body)

    attr_reader :port, :hits

    def initialize(status)
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      @hits = []
      @clients = []
      @thread = Thread.new do
        loop do
          client = @server.accept
          @clients << client
          verb, path, = client.gets.to_s.split
          headers = {}
          while (line = client.gets) && line != "\r\n"
            name, value = line.split(":", 2)
            headers[name.downcase] = value.to_s.strip
          end
          @hits << Hit.new(verb, path, headers, client.read(headers["content-length"].to_i))
          next unless status

          client.write "HTTP/1.1 #{status}\r\nLocation: /elsewhere\r\nContent-Length: #{REPLY_BODY.bytesize}\r\nConnection: close\r\n\r\n#{REPLY_BODY}"
          client.close
        end
      end
    end

    def url = "http://127.0.0.1:#{port}/services/#{SECRET}"

    def close
      @thread.kill
      @clients.each { |c| c.close unless c.closed? }
      @server.close
    end
  end

  setup do
    sign_in
    @receivers = []
    @app = App.create!(name: "Storefront", api_key: "nf_storefront")
  end

  teardown { @receivers.each(&:close) }

  test "a saved policy with a webhook offers Send test, one without a webhook does not" do
    with_hook = policy(receiver.url)
    without_hook = policy(nil, name: "Silent policy")

    assert find_control(with_hook), "no “#{LABEL}” action for a saved policy with a webhook"
    assert_nil find_control(without_hook), "“#{LABEL}” offered for a policy without a webhook"
  end

  test "Send test makes one JSON POST that says it is a test and names the app and policy" do
    hook = receiver
    send_test policy(hook.url)

    assert_equal 1, hook.hits.size, "exactly one request"
    hit = hook.hits.first
    assert_equal "POST", hit.verb
    assert_equal "/services/#{SECRET}", hit.path
    assert_match %r{\Aapplication/json}, hit.headers["content-type"]
    body = JSON.parse(hit.body)
    assert_equal "test", body["event"]
    assert_match(/\btest\b/i, body["text"])
    assert_includes body["text"], "Storefront"
    assert_includes body["text"], "Checkout errors"
  end

  [ "200 OK", "204 No Content" ].each do |status|
    test "after a #{status} response the page says the test was delivered" do
      hook = receiver(status)
      logged = capture_log { send_test policy(hook.url) }

      assert_equal 1, hook.hits.size
      assert_match DELIVERED, page_text
      assert_no_match(/failed|not delivered|not sent/i, page_text)
      assert_not_includes message_block(DELIVERED), "s3cr3t", "webhook secret in the message"
      assert_not_includes flash.to_h.values.join(" "), "s3cr3t", "webhook secret in the flash"
      assert_not_includes logged, "s3cr3t", "webhook secret in the log"
    end
  end

  [ "302 Found", "404 Not Found", "500 Internal Server Error" ].each do |status|
    test "after a #{status} response the page says delivery failed with the status" do
      hook = receiver(status)
      logged = capture_log { send_test policy(hook.url) }

      assert_equal 1, hook.hits.size, "one request: no retry and no redirect following"
      assert_failure hook.port
      assert_match(/\b#{status.to_i}\b/, message_block(FAILED))
      assert_not_includes logged, "s3cr3t", "webhook secret in the log"
    end
  end

  test "after a timeout the page says delivery failed and nothing more" do
    hook = receiver(nil) # accepts the request and never answers
    subject = policy(hook.url)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    send_test subject

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 20, "gave up in reasonable time"
    assert_equal 1, hook.hits.size, "one request: no retry"
    assert_failure hook.port
    assert_no_match(/HTTP \d{3}/, message_block(FAILED))
  end

  test "after a connection error the page says delivery failed and nothing more" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close # nothing listens here
    logged = capture_log { send_test policy("http://127.0.0.1:#{port}/services/#{SECRET}") }

    assert_failure port
    assert_no_match(/HTTP \d{3}/, message_block(FAILED))
    assert_not_includes logged, "s3cr3t", "webhook secret in the log"
  end

  test "a test to a blocked port is not sent and the page says why" do
    hook = receiver
    subject = policy(hook.url)
    guarded { send_test subject }

    assert_empty hook.hits, "nothing may be sent"
    assert_match(/not sent/i, page_text)
    assert_includes page_text, "webhooks must use port 80 or 443"
    assert_no_match DELIVERED, page_text
  end

  # These are saved while private addresses are allowed, as a policy whose
  # host later starts resolving to an internal address would be.
  {
    "a private IP address" => [ "http://10.1.2.3/services/#{SECRET}", "webhooks must point at a public internet address" ],
    "a host name that resolves to a private address" => [ "http://localhost/services/#{SECRET}", "webhooks must point at a public internet address" ],
    "a host that does not resolve" => [ "https://hooks.example.invalid/services/#{SECRET}", "the webhook host does not resolve" ]
  }.each do |what, (url, reason)|
    test "a test to #{what} is not sent and the page says why" do
      subject = policy(url)
      logged = capture_log { guarded { send_test subject } }

      assert_match(/not sent/i, page_text)
      assert_includes page_text, reason
      assert_no_match DELIVERED, page_text
      assert_not_includes message_block(/not sent/i), "s3cr3t", "webhook secret in the message"
      assert_not_includes logged, "s3cr3t", "webhook secret in the log"
    end
  end

  test "sending a test creates no incident and changes no record, whatever the outcome" do
    good = receiver
    bad = receiver("500 Internal Server Error")
    delivered = policy(good.url)
    failing = policy(bad.url, name: "Failing hook")
    # An open incident must not be re-notified, annotated or closed.
    Incident.create!(app: @app, alert_policy: delivered, opened_at: 5.minutes.ago, threshold: 5, opened_value: 12, peak_value: 15)
    before = records

    send_test delivered
    send_test failing
    guarded { send_test delivered }

    assert_equal 1, good.hits.size
    assert_equal "test", JSON.parse(good.hits.first.body)["event"]
    assert_equal 1, bad.hits.size
    assert_equal before, records
  end

  private

  def receiver(status = "200 OK") = Receiver.new(status).tap { |r| @receivers << r }

  def policy(url, name: "Checkout errors")
    @app.alert_policies.create!(name: name, metric: "error_rate", comparison: "above", threshold: 5,
                                window_minutes: 5, min_samples: 10, webhook_url: url)
  end

  def records
    [ AlertPolicy, Incident ].map { |model| model.order(:id).map(&:attributes) }
  end

  # Runs with the webhook guard on, as in production.
  def guarded
    was = Rails.configuration.x.webhooks_allow_private
    Rails.configuration.x.webhooks_allow_private = false
    yield
  ensure
    Rails.configuration.x.webhooks_allow_private = was
  end

  def capture_log
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    logger.level = Logger::DEBUG
    Rails.logger.broadcast_to(logger)
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  # The "Send test" control for +policy+ as [page node, control node], or nil.
  def find_control(policy)
    edit = "/apps/#{@app.to_param}/alerts/#{policy.id}/edit"
    [ edit, "/apps/#{@app.to_param}/alerts" ].each do |path|
      get path
      assert_response :success
      page = Nokogiri::HTML(response.body)
      control = page.css("button, input[type=submit], a[data-turbo-method], a[data-method]").find do |el|
        next false unless (el.name == "input" ? el["value"] : el.text).to_s.strip == LABEL
        # The Alerts page lists every policy, so the control must be this one's.
        next true if path == edit

        form = owner_form(page, el)
        [ el["href"], el["formaction"], form && form["action"] ].compact.any? { |a| a.match?(%r{/alerts/#{policy.id}(\D|\z)}) }
      end
      return [ page, control ] if control
    end
    nil
  end

  def owner_form(page, el)
    el["form"] ? page.at_css("form##{el['form']}") : el.ancestors("form").first
  end

  # Clicks "Send test" and follows to the page the developer ends up on.
  def send_test(policy)
    found = find_control(policy)
    assert found, "no “#{LABEL}” action for policy “#{policy.name}”"
    page, control = found

    if control.name == "a"
      verb = control["data-turbo-method"] || control["data-method"]
      process verb.downcase.to_sym, control["href"]
    else
      form = owner_form(page, control)
      assert form, "“#{LABEL}” is not attached to a form"
      fields = form_fields(form)
      fields << [ control["name"], control["value"].to_s ] if control["name"]
      verb = (control["formmethod"] || form["method"] || "get").downcase
      process verb.to_sym, control["formaction"] || form["action"],
              params: Rack::Utils.parse_nested_query(URI.encode_www_form(fields))
    end
    follow_redirect! while response.redirect?
    assert_includes [ 200, 422 ], response.status
  end

  def form_fields(form)
    form.css("input, select, textarea").filter_map do |el|
      type = el["type"].to_s.downcase
      next if el["name"].nil? || el["disabled"] || %w[submit button image reset file].include?(type)
      next if %w[checkbox radio].include?(type) && el["checked"].nil?

      value = case el.name
      when "select" then (el.at_css("option[selected]") || el.at_css("option"))&.then { |o| o["value"] || o.text }
      when "textarea" then el.text
      else el["value"] || (type == "checkbox" ? "on" : "")
      end
      [ el["name"], value.to_s ]
    end
  end

  def page_text
    Nokogiri::HTML(response.body).at_css("main").text.squish
  end

  # Text of the block (flash, callout, paragraph) that carries +pattern+.
  def message_block(pattern)
    main = Nokogiri::HTML(response.body).at_css("main")
    node = main.css("*").select { |el| el.text.squish.match?(pattern) }.min_by { |el| el.text.length }
    assert node, "the page has no message matching #{pattern.inspect}: #{page_text.truncate(600)}"
    node = node.parent until %w[div p li main].include?(node.name)
    node.text.squish
  end

  def assert_failure(port)
    assert_match FAILED, page_text
    assert_no_match DELIVERED, page_text
    assert_no_match NETWORK_DETAIL, page_text
    [ "127.0.0.1", port.to_s, "/services/" ].each do |detail|
      assert_not_includes message_block(FAILED), detail, "network detail in the failure message"
    end
    assert_not_includes flash.to_h.values.join(" "), "s3cr3t", "webhook secret in the flash"
  end
end

require_relative "email_support"

# An error-rate incident leads straight to the errors behind it.
#
# Traffic and errors arrive through the ingest API, evaluation is what
# `rails rubyapm:alerts` runs, links are read from the pages and notifications
# from the policy's webhook (and, below, from the alert email).
module ErrorRateIncidentIngest
  private

  # One agent payload for one minute: web or job traffic with a 25 % error rate.
  def traffic_bucket(minutes_ago:, tx_type:, tx:)
    { "transactions" => [ { "type" => tx_type, "name" => tx, "count" => 40, "total" => 4000.0, "min" => 100, "max" => 100,
                            "errors" => 10, "apdex" => [ 40, 0, 0 ] } ], "errors" => [] }.merge(bucket_head(minutes_ago))
  end

  def error_bucket(error_class, count, minutes_ago:, tx_type: "web", tx: "OrdersController#create",
                   message: nil, handled: false)
    head = bucket_head(minutes_ago)
    error = { "tx_type" => tx_type, "tx" => tx, "class" => error_class, "message" => message || "#{error_class} happened",
              "backtrace" => [ "app/models/#{error_class.underscore}.rb:3" ], "count" => count, "handled" => handled,
              "last_at" => head["ts"].to_f }
    { "transactions" => [], "errors" => [ error ] }.merge(head)
  end

  def bucket_head(minutes_ago)
    { "id" => SecureRandom.uuid, "ts" => Time.current.to_i / 60 * 60 - minutes_ago * 60, "sql" => [] }
  end

  def ingest(app, bucket, session: self)
    session.post "/api/v1/ingest", params: { "v" => 1, "app" => app.name, "buckets" => [ bucket ] }.to_json,
                                   headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_equal 202, session.response.status
  end

  def fingerprint(app, error_class) = ErrorGroup.find_by!(app_id: app.id, error_class: error_class).fingerprint
end

class ErrorRateIncidentErrorsTest < ActionDispatch::IntegrationTest
  include ErrorRateIncidentIngest

  BASE_URL = "https://apm.example.test/apm"
  POLICY = "Web error rate high"

  setup do
    @old_base_url = ENV["RUBY_APM_BASE_URL"]
    ENV["RUBY_APM_BASE_URL"] = BASE_URL
    @hook = EmailAcceptance::WebhookReceiver.new

    # Half way through a minute: with a 5 minute window, the minutes 1..5 ago are evaluated.
    travel_to Time.at(Time.now.to_i / 60 * 60 + 30).utc

    sign_in
    @app = quiet_app("Shopwell")
  end

  teardown do
    @hook.close
    ENV["RUBY_APM_BASE_URL"] = @old_base_url
  end

  # --- Investigate → ---------------------------------------------------------

  test "investigate on an open error-rate incident opens the Errors page for its window, from every page" do
    incident = open_incident(POLICY)
    ingest @app, error_bucket("CardDeclined", 7, minutes_ago: 3)
    # A transaction policy keeps linking to its transaction.
    open_incident("Checkout failing", tx_name: "OrdersController#create")

    get "/apps/#{@app.to_param}/alerts"
    assert_response :success
    table_link = css_select("tr").select { |tr| tr.text.include?(POLICY) }
                                 .flat_map { |tr| tr.css("a").to_a }.find { |a| a.text.include?("Investigate") }
    assert table_link, "no Investigate link in the incidents table"
    assert_errors_page_link table_link["href"], incident
    assert_errors_page_link callout_link("/apps/#{@app.to_param}/alerts", POLICY), incident

    overview = callout_link("/apps/#{@app.to_param}", POLICY)
    assert_errors_page_link overview, incident
    assert_equal "/apps/#{@app.to_param}/transaction",
                 URI(callout_link("/apps/#{@app.to_param}", "Checkout failing")).path

    get "/apps"
    assert_response :success
    card_link = css_select("a").find { |a| a.text.include?(POLICY) }
    assert card_link, "the Applications page does not name the incident"
    assert_errors_page_link card_link["href"], incident

    get overview
    assert_response :success
    assert_select "h1", "Errors"
    assert_select "td a", text: "CardDeclined"
  end

  test "investigate on a closed error-rate incident shows the errors of that time, not of now" do
    incident = open_incident(POLICY, opened_at: 3.hours.ago, closed_at: 170.minutes.ago)
    ingest @app, error_bucket("ThenError", 7, minutes_ago: 182)
    ingest @app, error_bucket("NowError", 7, minutes_ago: 3)

    get "/apps/#{@app.to_param}/alerts"
    link = css_select("a").find { |a| a.text.include?("Investigate") }
    assert link, "no Investigate link"
    assert_errors_page_link link["href"], incident

    get link["href"]
    assert_response :success
    assert_select "td a", text: "ThenError"
    assert_select "td a", text: "NowError", count: 0
  end

  test "investigate on a job error-rate incident opens the Errors page too" do
    incident = open_incident("Jobs failing", tx_type: "job")

    assert_errors_page_link callout_link("/apps/#{@app.to_param}", "Jobs failing"), incident
  end

  # --- The opened notification -----------------------------------------------

  test "the webhook lists the 3 most frequent errors with class, message, count in the window and link" do
    policy = create_policy
    ingest @app, traffic_bucket(minutes_ago: 2, tx_type: "web", tx: "OrdersController#create")
    # Less frequent in the window than PaymentError, but far more frequent before it.
    ingest @app, error_bucket("SearchError", 900, minutes_ago: 30)
    ingest @app, error_bucket("SearchError", 61, minutes_ago: 2)
    # Summed over the window's minutes and over transactions.
    ingest @app, error_bucket("PaymentError", 100, minutes_ago: 2)
    ingest @app, error_bucket("PaymentError", 37, minutes_ago: 5, tx: "CartsController#update")
    ingest @app, error_bucket("MailError", 43, minutes_ago: 3, message: "bounced <!channel>")
    ingest @app, error_bucket("FourthError", 12, minutes_ago: 2)
    # Outside the evaluated window: the minute still filling, and before it.
    ingest @app, error_bucket("LateError", 700, minutes_ago: 0)
    ingest @app, error_bucket("OldError", 800, minutes_ago: 7)
    evaluate

    body = opened_body(policy)
    errors = body["errors"]
    assert errors, "the webhook has no errors"
    assert_equal %w[PaymentError SearchError MailError], errors.map { |e| e["error_class"] }
    assert_equal [ 137, 61, 43 ], errors.map { |e| e["count"] }
    assert_equal "PaymentError happened", errors.first["message"]
    errors.each { |e| assert_equal error_url(e["error_class"]), without_query(e["url"]) }

    text = body["text"]
    errors.each do |e|
      assert_includes text, e["error_class"]
      assert_includes text, e["message"]
      assert_includes text, e["url"]
    end
    prose = text.gsub(%r{https?://\S+}, "")
    [ 137, 61, 43 ].each { |n| assert_match(/(?<!\d)#{n}(?!\d)/, prose) }
    positions = %w[PaymentError SearchError MailError].map { |c| text.index(c) }
    assert_equal positions.sort, positions, "most frequent first"
    %w[FourthError LateError OldError].each { |c| assert_not_includes text, c }
    assert_not_includes text, "<!channel>", "a message must not ping a Slack channel"
    assert_includes text, "#{BASE_URL}/apps/#{@app.to_param}/alerts?incident=#{policy.open_incident.id}"

    # The resolved notification is as before.
    travel 20.minutes
    ingest @app, { "transactions" => [ { "type" => "web", "name" => "OrdersController#create", "count" => 100, "total" => 100.0,
                                         "errors" => 0, "apdex" => [ 100, 0, 0 ] } ], "errors" => [] }.merge(bucket_head(2))
    evaluate
    resolved = @hook.bodies.last
    assert_equal "resolved", resolved["event"]
    assert_not_includes resolved["text"], "PaymentError"
    assert_not resolved.key?("errors")
  end

  test "ignored and handled groups are left out without taking up places in the list" do
    policy = create_policy
    ingest @app, traffic_bucket(minutes_ago: 2, tx_type: "web", tx: "OrdersController#create")
    ingest @app, error_bucket("NoisyError", 1, minutes_ago: 30)
    patch "/apps/#{@app.to_param}/errors/#{fingerprint(@app, 'NoisyError')}/status", params: { to: "ignored" }
    ingest @app, error_bucket("NoisyError", 900, minutes_ago: 2)
    ingest @app, error_bucket("RescuedError", 800, minutes_ago: 2, handled: true)
    ingest @app, error_bucket("PaymentError", 30, minutes_ago: 2)
    ingest @app, error_bucket("SearchError", 20, minutes_ago: 2)
    ingest @app, error_bucket("MailError", 10, minutes_ago: 2)
    evaluate

    body = opened_body(policy)
    assert_equal %w[PaymentError SearchError MailError], listed(body)
    %w[NoisyError RescuedError].each { |c| assert_not_includes body["text"], c }
  end

  test "a web policy lists only web errors and a job policy only job errors" do
    web = create_policy
    jobs = create_policy(name: "Job error rate high", tx_type: "job")
    ingest @app, traffic_bucket(minutes_ago: 2, tx_type: "web", tx: "OrdersController#create")
    ingest @app, traffic_bucket(minutes_ago: 2, tx_type: "job", tx: "SyncJob")
    ingest @app, error_bucket("WebError", 5, minutes_ago: 2)
    ingest @app, error_bucket("JobError", 50, minutes_ago: 2, tx_type: "job", tx: "SyncJob")
    evaluate

    assert web.reload.open_incident
    assert jobs.reload.open_incident
    bodies = @hook.bodies.index_by { |b| b["policy"] }
    assert_equal [ "WebError" ], listed(bodies.fetch(POLICY))
    assert_equal [ "JobError" ], listed(bodies.fetch("Job error rate high"))
    assert_not_includes bodies.fetch(POLICY)["text"], "JobError"
    assert_not_includes bodies.fetch("Job error rate high")["text"], "WebError"
  end

  test "a policy with a transaction name lists and counts only that transaction's errors" do
    policy = create_policy(tx_name: "OrdersController#create")
    ingest @app, traffic_bucket(minutes_ago: 2, tx_type: "web", tx: "OrdersController#create")
    ingest @app, error_bucket("PaymentError", 8, minutes_ago: 2)
    ingest @app, error_bucket("PaymentError", 500, minutes_ago: 2, tx: "CartsController#update")
    ingest @app, error_bucket("CartError", 600, minutes_ago: 2, tx: "CartsController#update")
    evaluate

    body = opened_body(policy)
    assert_equal [ "PaymentError" ], listed(body)
    assert_equal 8, body["errors"].first["count"]
    assert_not_includes body["text"], "CartError"
  end

  test "with no qualifying error the notification is sent, worded as before" do
    bare = create_policy
    ingest @app, traffic_bucket(minutes_ago: 2, tx_type: "web", tx: "OrdersController#create")
    ingest @app, error_bucket("RescuedError", 9, minutes_ago: 2, handled: true)
    # Another app, with a qualifying error, in the same evaluation.
    other = quiet_app("Backoffice")
    create_policy(app: other)
    ingest other, traffic_bucket(minutes_ago: 2, tx_type: "web", tx: "OrdersController#create")
    ingest other, error_bucket("PaymentError", 9, minutes_ago: 2)
    evaluate

    bodies = @hook.bodies.index_by { |b| b["app"] }
    incident = bare.reload.open_incident
    assert_equal "🔴 Opened: Shopwell · #{POLICY} — Error rate (%) is 25.0% (threshold above 5.0%). " \
                 "#{BASE_URL}/apps/#{@app.to_param}/alerts?incident=#{incident.id}", bodies.fetch("Shopwell")["text"]
    assert_empty Array(bodies.fetch("Shopwell")["errors"])
    assert_equal [ "PaymentError" ], listed(bodies.fetch("Backoffice"))
  end

  private

  def quiet_app(name)
    App.create!(name: name, api_key: "nf_#{name.downcase}").tap { |a| a.alert_policies.destroy_all }
  end

  def create_policy(name: POLICY, app: @app, tx_type: "web", tx_name: nil)
    app.alert_policies.create!(name: name, metric: "error_rate", comparison: "above", threshold: 5,
                               tx_type: tx_type, tx_name: tx_name, webhook_url: @hook.url)
  end

  def open_incident(name, tx_type: "web", tx_name: nil, opened_at: 20.minutes.ago, closed_at: nil)
    policy = create_policy(name: name, tx_type: tx_type, tx_name: tx_name)
    Incident.create!(app: @app, alert_policy: policy, opened_at: opened_at, closed_at: closed_at,
                     threshold: 5, opened_value: 6, peak_value: 6, last_value: 6)
  end

  def callout_link(page, policy_name)
    get page
    assert_response :success
    callout = css_select(".callout").find { |c| [ policy_name, "Open: #{policy_name}" ].include?(c.at_css("strong")&.text) }
    assert callout, "no callout for #{policy_name} on #{page}"
    callout.css("a").find { |a| a.text.include?("investigate") }["href"]
  end

  def assert_errors_page_link(href, incident)
    uri = URI(href)
    assert_equal "/apps/#{incident.app.to_param}/errors", uri.path
    query = Rack::Utils.parse_query(uri.query)
    zoom = incident.zoom_range
    assert_equal [ zoom[:from].to_s, zoom[:to].to_s ], query.values_at("from", "to"), "the incident's time window"
  end

  def evaluate = AlertEvaluator.run(now: Time.current)

  def opened_body(policy)
    assert policy.reload.open_incident, "precondition: the incident opened"
    assert_equal [ "opened" ], @hook.bodies.map { |b| b["event"] }
    @hook.bodies.first
  end

  def listed(body) = Array(body["errors"]).map { |e| e["error_class"] }

  def error_url(error_class) = "#{BASE_URL}/apps/#{@app.to_param}/errors/#{fingerprint(@app, error_class)}"

  def without_query(url) = url.to_s.split("?").first
end

class ErrorRateIncidentErrorsEmailTest < EmailAcceptance::TestCase
  include ErrorRateIncidentIngest

  test "the opened email lists the errors with class, message, count and link" do
    user("ada@example.com", role: "admin")
    app = quiet_app("Storefront")
    policy = error_policy(app, "Checkout errors")
    server = smtp
    breaking(app)
    api = ActionDispatch::Integration::Session.new(Rails.application)
    ingest app, error_bucket("SearchError", 61, minutes_ago: 2), session: api
    ingest app, error_bucket("PaymentError", 137, minutes_ago: 3), session: api
    ingest app, error_bucket("OldError", 800, minutes_ago: 30), session: api

    evaluate_alerts(smtp_env(server.port))

    assert policy.reload.open_incident, "precondition: the incident opened"
    assert_equal 1, server.messages.size
    text = readable(server.messages.first)
    prose = text.gsub(%r{https?://[^\s"<>]+}, "")
    [ [ "PaymentError", 137 ], [ "SearchError", 61 ] ].each do |error_class, count|
      assert_includes prose, error_class
      assert_includes prose, "#{error_class} happened"
      assert_match(/(?<!\d)#{count}(?!\d)/, prose)
      assert_includes text, "#{BASE_URL}/apps/#{app.to_param}/errors/#{fingerprint(app, error_class)}"
    end
    assert_operator prose.index("PaymentError"), :<, prose.index("SearchError"), "most frequent first"
    assert_not_includes text, "OldError"
  end

  private

  # Committed rows: remove what ingest added before the apps go.
  def wipe
    [ ErrorEvent, ErrorRollup, ErrorGroup, IngestedBucket, Host ].each(&:delete_all)
    super
  end
end

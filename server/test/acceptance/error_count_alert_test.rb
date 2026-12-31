require_relative "email_support"

# Alert policies can fire when one error happens too often ("error_count").
#
# Errors arrive through the ingest API, the policy is created with the alert
# form, evaluation is what `rails rubyapm:alerts` runs, and notifications are
# read from the policy's webhook.
class ErrorCountAlertTest < ActionDispatch::IntegrationTest
  BASE_URL = "https://apm.example.test/apm"
  WINDOW = 5

  setup do
    @old_base_url = ENV["RUBY_APM_BASE_URL"]
    ENV["RUBY_APM_BASE_URL"] = BASE_URL
    @hook = EmailAcceptance::WebhookReceiver.new

    # Half way through a minute, so the minutes used below are unambiguous.
    @now = Time.at(Time.now.to_i / 60 * 60 + 30).utc
    travel_to @now

    sign_in
    @app = quiet_app("Storefront")
  end

  teardown do
    @hook.close
    ENV["RUBY_APM_BASE_URL"] = @old_base_url
  end

  test "the alert form offers error_count and saves a policy with threshold N" do
    get "/apps/#{@app.to_param}/alerts/new"
    assert_response :success
    assert_select "select[name='alert_policy[metric]'] option[value=error_count]"

    policy = create_policy(threshold: 100)
    assert_equal "error_count", policy.metric
    assert_equal 100, policy.threshold
    assert_equal WINDOW, policy.window_minutes

    get "/apps/#{@app.to_param}/alerts/#{policy.id}/edit"
    assert_response :success
    assert_select "select[name='alert_policy[metric]'] option[value=error_count][selected]"
  end

  test "fires when one group has more than N occurrences in the window" do
    policy = create_policy(threshold: 100)
    # 101 in total, spread over several minutes and two transactions.
    occur "PaymentError", 40, minutes_ago: 2
    occur "PaymentError", 40, minutes_ago: 3
    occur "PaymentError", 21, minutes_ago: 4, tx: "Carts#update"
    evaluate

    assert policy.reload.open_incident, "101 occurrences > 100 should open an incident"
    assert_equal [ "opened" ], events

    get "/apps/#{@app.to_param}/alerts"
    assert_response :success
  end

  test "fires for a small threshold too" do
    policy = create_policy(threshold: 3)
    occur "PaymentError", 4, minutes_ago: 2
    evaluate

    assert policy.reload.open_incident, "4 occurrences > 3 should open an incident"
  end

  test "exactly N occurrences do not fire" do
    policy = create_policy(threshold: 100)
    occur "PaymentError", 100, minutes_ago: 2
    evaluate
    assert_no_incident policy

    occur "PaymentError", 1, minutes_ago: 3
    evaluate
    assert policy.reload.open_incident, "one more occurrence makes it more than N"
  end

  test "occurrences of different groups are not added together" do
    policy = create_policy(threshold: 100)
    occur "PaymentError", 60, minutes_ago: 2
    occur "SearchError", 60, minutes_ago: 2
    occur "MailError", 60, minutes_ago: 3
    evaluate

    assert_no_incident policy
  end

  test "occurrences older than the window do not count" do
    policy = create_policy(threshold: 100)
    occur "PaymentError", 90, minutes_ago: 9
    occur "PaymentError", 90, minutes_ago: 2
    evaluate

    assert_no_incident policy
  end

  test "another app's errors do not count" do
    policy = create_policy(threshold: 100)
    other = quiet_app("Backoffice")
    occur "PaymentError", 60, minutes_ago: 2
    occur "PaymentError", 60, minutes_ago: 2, app: other
    evaluate

    assert_no_incident policy
  end

  test "the notification names the group, its count in the window and its URL" do
    create_policy(threshold: 100)
    occur "PaymentError", 500, minutes_ago: 30 # in the group's total, not in the window
    occur "PaymentError", 100, minutes_ago: 2
    occur "PaymentError", 37, minutes_ago: 3
    occur "SearchError", 12, minutes_ago: 2
    evaluate

    assert_equal [ "opened" ], events
    text = @hook.bodies.first["text"]
    assert_includes text, group_url("PaymentError")
    prose = text.gsub(%r{https?://\S+}, "")
    assert_includes prose, "PaymentError"
    assert_match(/(?<!\d)137(?!\d)/, prose, "the group's count in the window")
    assert_not_includes text, "SearchError"
  end

  test "an ignored group does not fire" do
    policy = create_policy(threshold: 100)
    occur "NoisyError", 1, minutes_ago: 30
    ignore "NoisyError"
    occur "NoisyError", 500, minutes_ago: 2
    evaluate

    assert_no_incident policy
  end

  test "an ignored group does not stop another group from firing and is not named" do
    policy = create_policy(threshold: 100)
    occur "NoisyError", 900, minutes_ago: 2
    ignore "NoisyError"
    occur "PaymentError", 150, minutes_ago: 2
    evaluate

    assert policy.reload.open_incident
    assert_equal [ "opened" ], events
    text = @hook.bodies.first["text"]
    assert_includes text, "PaymentError"
    assert_includes text, group_url("PaymentError")
    assert_not_includes text, "NoisyError"
    assert_not_includes text, group_url("NoisyError")
  end

  test "the incident stays open while a group is above N and resolves after a quiet window" do
    policy = create_policy(threshold: 100)
    occur "PaymentError", 150, minutes_ago: 1
    evaluate
    incident = policy.reload.open_incident
    assert incident, "incident opened"

    # The spike is still inside the window, although nothing new happens.
    evaluate_each_minute(WINDOW - 2)
    assert incident.reload.open?, "resolved while the group still had more than N in the window"
    assert_equal [ "opened" ], events

    # One full window after the group dropped back, with room to spare.
    evaluate_each_minute(WINDOW + 4)
    assert_not incident.reload.open?, "still open after a full window with no group above N"
    assert_equal [ "opened", "resolved" ], events
    assert_equal 1, policy.incidents.count
  end

  test "the incident stays open while any other group is above N" do
    policy = create_policy(threshold: 100)
    occur "PaymentError", 150, minutes_ago: 1
    evaluate
    incident = policy.reload.open_incident
    assert incident, "incident opened"

    # PaymentError goes quiet; SearchError keeps spiking for two more windows.
    (WINDOW * 2).times do
      advance_minute
      occur "SearchError", 150, minutes_ago: 1
      evaluate
      assert incident.reload.open?, "resolved although a group is above N"
    end

    evaluate_each_minute(WINDOW * 2 + 2)
    assert_not incident.reload.open?
    assert_equal 1, policy.incidents.count
  end

  test "errors at or below N do not keep the incident open" do
    policy = create_policy(threshold: 100)
    occur "PaymentError", 150, minutes_ago: 1
    evaluate
    incident = policy.reload.open_incident
    assert incident, "incident opened"

    # Still happening, 20 a minute: at most 100 in any 5 minute window.
    (WINDOW * 2 + 2).times do
      advance_minute
      occur "PaymentError", 20, minutes_ago: 1
      evaluate
    end

    assert_not incident.reload.open?
    assert_equal [ "opened", "resolved" ], events
  end

  private

  def quiet_app(name)
    App.create!(name: name, api_key: "nf_#{name.downcase}").tap { |a| a.alert_policies.destroy_all }
  end

  def create_policy(threshold:)
    post "/apps/#{@app.to_param}/alerts", params: { alert_policy: {
      name: "Error spike", metric: "error_count", comparison: "above", threshold: threshold,
      window_minutes: WINDOW, min_samples: 10, tx_type: "web", webhook_url: @hook.url
    } }
    assert_response :redirect, "the error_count policy was not saved"
    @app.alert_policies.find_by!(name: "Error spike")
  end

  # +count+ occurrences of one error, reported the way the agent does.
  def occur(error_class, count, minutes_ago:, tx: "Orders#create", app: @app)
    ts = Time.current.to_i / 60 * 60 - minutes_ago * 60
    error = { "tx_type" => "web", "tx" => tx, "class" => error_class, "message" => "#{error_class} happened",
              "backtrace" => [ "app/models/#{error_class.underscore}.rb:3" ], "count" => count, "last_at" => ts.to_f }
    bucket = { "id" => SecureRandom.uuid, "ts" => ts, "transactions" => [], "sql" => [], "errors" => [ error ] }
    post "/api/v1/ingest", params: { "v" => 1, "app" => app.name, "buckets" => [ bucket ] }.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
  end

  def group(error_class) = ErrorGroup.find_by!(app_id: @app.id, error_class: error_class)

  def group_url(error_class) = "#{BASE_URL}/apps/#{@app.to_param}/errors/#{group(error_class).fingerprint}"

  def ignore(error_class)
    patch "/apps/#{@app.to_param}/errors/#{group(error_class).fingerprint}/status", params: { to: "ignored" }
    assert_equal "ignored", group(error_class).status
  end

  def evaluate = AlertEvaluator.run(now: Time.current)

  def advance_minute = travel_to(Time.current + 1.minute)

  def evaluate_each_minute(minutes)
    minutes.times do
      advance_minute
      evaluate
    end
  end

  def events = @hook.bodies.map { |b| b["event"] }

  def assert_no_incident(policy)
    assert_not_nil policy.reload.last_evaluated_at, "policy was not evaluated"
    assert_equal 0, policy.incidents.count
    assert_empty @hook.bodies
  end
end

require "test_helper"

class ErrorCountAlertDetailsTest < ActionDispatch::IntegrationTest
  setup do
    sign_in
    @app = App.create!(name: "Spiky", api_key: "nf_spiky")
    @policy = @app.alert_policies.create!(name: "Spike", metric: "error_count", comparison: "above", threshold: 2)
    @now = Time.current.beginning_of_minute + 30.seconds
  end

  def occurrences(count, fingerprint: "abc", tx_type: "web")
    ErrorGroup.find_or_create_by!(app_id: @app.id, fingerprint: fingerprint) do |g|
      g.error_class = "PaymentError"
      g.message = "<!channel> declined"
    end
    ErrorRollup.create!(app_id: @app.id, ts: @now.beginning_of_minute - 2.minutes, fingerprint: fingerprint,
                        tx_type: tx_type, tx_name: "Orders#create", count: count)
  end

  def evaluate(at = @now) = AlertEvaluator.new(@policy, now: at).evaluate

  test "only an upper limit makes sense" do
    @policy.comparison = "below"
    assert_not @policy.valid?
    @policy.assign_attributes(comparison: "above", threshold: -1)
    assert_not @policy.valid?
  end

  test "counts the policy's transaction type only" do
    occurrences 50, tx_type: "job"
    evaluate
    assert_nil @policy.open_incident
  end

  test "investigate leads to the error, and the message cannot mention a Slack channel" do
    occurrences 3
    evaluate
    incident = @policy.open_incident
    assert_equal "abc", incident.error_fingerprint

    get "/apps/#{@app.to_param}/alerts"
    assert_select "a[href^=?]", "/apps/#{@app.to_param}/errors/abc?", text: "investigate →"
    assert_includes response.body, "3 times"

    notifier = Notifier.new(incident, :opened, errors: [ [ "abc", 3 ] ])
    assert_includes notifier.payload[:text], "‹!channel› declined — 3 times in 5 min"
    assert_includes Notifier.new(incident, :resolved).payload[:text], "no error has occurred more than 2 times"
  end
end

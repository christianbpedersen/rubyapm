require_relative "not_reporting_support"

# What happens to the incidents of metric policies when an app goes silent.
class SilentAppIncidentsTest < NotReportingTestCase
  def open_policies(app)
    app.incidents.open.includes(:alert_policy).map { |i| i.alert_policy.name }
  end

  test "incidents stay open when the app goes down, and no resolved notification is sent" do
    app = new_app("Down Shop")
    hooks = [ "Web error rate high", "Web Apdex low" ].to_h do |name|
      hook = webhook
      app.alert_policies.find_by!(name: name).update!(webhook_url: hook.url)
      [ name, hook ]
    end
    minutes 7, app => :errors
    assert_empty [ "Web Apdex low", "Web error rate high" ] - open_policies(app), "precondition: both incidents are open"
    ids = app.incidents.open.where(alert_policy: app.alert_policies.where(name: hooks.keys)).ids

    minutes 20

    assert_equal ids.sort, Incident.open.where(id: ids).ids.sort, "both incidents are still open"
    hooks.each { |name, hook| assert_equal %w[opened], hook.bodies.map { |b| b["event"] }, "#{name}: no resolved notification" }

    # Back and healthy: they resolve as usual.
    minutes 7, app => :healthy
    assert_empty Incident.open.where(id: ids).ids, "resolved once healthy data arrives"
    hooks.each_value { |hook| assert_equal %w[opened resolved], hook.bodies.map { |b| b["event"] } }
  end

  test "slow query, external API and longer window incidents stay open on silence too" do
    app = new_app("Silent Extras")
    app.alert_policies.destroy_all
    [ { name: "Slow queries", metric: "slow_queries", threshold: 1 },
      { name: "Stripe slow", metric: "external_avg", target: "api.stripe.com", threshold: 1000 },
      { name: "Long errors", metric: "error_rate", threshold: 5, window_minutes: 12 },
      { name: "Checkout p95", metric: "p95", tx_name: NotReportingPayloads::TX, threshold: 1000, window_minutes: 2 } ]
      .each { |attrs| app.alert_policies.create!(comparison: "above", min_samples: 1, **attrs) }
    minutes 6, app => :sick
    names = [ "Checkout p95", "Long errors", "Slow queries", "Stripe slow" ]
    assert_equal names, (open_policies(app) & names).sort, "precondition: all four are open"
    ids = app.incidents.open.where(alert_policy: app.alert_policies.where(name: names)).ids

    minutes 25

    still_open = Incident.open.where(id: ids).includes(:alert_policy).map { |i| i.alert_policy.name }.sort
    assert_equal names, still_open
  end

  test "throughput policies keep treating silence as 0 rpm" do
    app = new_app("Throughput Shop")
    busy_hook = webhook
    busy = app.alert_policies.create!(name: "Traffic spike", metric: "throughput", comparison: "above", threshold: 10,
                                      window_minutes: 5, webhook_url: busy_hook.url)
    quiet = app.alert_policies.create!(name: "Traffic gone", metric: "throughput", comparison: "below", threshold: 1,
                                       window_minutes: 5)
    minutes 7, app => :errors
    assert busy.reload.open_incident, "precondition: spike open"
    assert_nil quiet.reload.open_incident
    errors = app.alert_policies.find_by!(name: "Web error rate high")
    assert errors.open_incident, "precondition: error incident open"

    minutes 15

    assert_nil busy.reload.open_incident, "0 rpm resolves an \"above\" throughput incident"
    assert_equal %w[opened resolved], busy_hook.bodies.map { |b| b["event"] }
    assert quiet.reload.open_incident, "0 rpm opens a \"below\" throughput incident"
    assert errors.reload.open_incident, "the error rate incident is not resolved by silence"
  end
end

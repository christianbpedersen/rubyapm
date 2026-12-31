require "test_helper"
require "rake"
require_relative "email_support" # for its webhook receiver
require_relative "not_reporting/payloads"

# Everything goes through public interfaces: payloads are POSTed to the ingest
# API, alerts are evaluated with `rails rubyapm:alerts` (once a minute, on a
# travelling clock, as on a running server) and results are read from the
# dashboard, the REST and MCP APIs and webhooks.
#
# An incident counts as the "not reporting" one when its policy name or
# condition says "not reporting".
class NotReportingTestCase < ActionDispatch::IntegrationTest
  NOT_REPORTING = /not[ _\-]reporting/i

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("rubyapm:alerts")
    @webhooks = []
    # Only ever forwards from the real clock, so the server has been up for a
    # while in every sense by the time an app goes quiet.
    travel_to Time.at((Time.now.to_i / 60 + 1) * 60 + 30)
  end

  teardown { @webhooks.each(&:close) }

  private

  def new_app(name)
    App.create!(name: name, api_key: "nf_#{SecureRandom.hex(8)}")
  end

  def webhook
    EmailAcceptance::WebhookReceiver.new.tap { |w| @webhooks << w }
  end

  def send_payload(app, kind)
    post "/api/v1/ingest", params: NotReportingPayloads.document(kind).to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
  end

  def evaluate_alerts
    task = Rake::Task["rubyapm:alerts"]
    task.reenable
    task.invoke
  end

  # Lets +count+ minutes pass. In each, the apps in +reports+ send a payload
  # and then the alerts are evaluated.
  def minutes(count, reports = {})
    count.times do
      travel 1.minute
      reports.each { |app, kind| send_payload(app, kind) }
      evaluate_alerts
    end
  end

  def api_headers
    @api_headers ||= begin
      user = User.create!(email: "api-#{SecureRandom.hex(4)}@example.com", role: "member")
      { "Authorization" => "Bearer #{ApiToken.issue!(kind: 'personal', user: user, name: 'acceptance').token}" }
    end
  end

  def rest_incidents(app)
    get "/api/v1/apps/#{app.id}/incidents", headers: api_headers
    assert_response :success
    JSON.parse(response.body).fetch("incidents")
  end

  def mcp_incidents(app)
    post "/mcp", params: { jsonrpc: "2.0", id: 1, method: "tools/call",
                           params: { name: "apm_incidents", arguments: { app: app.name } } }.to_json,
                 headers: api_headers.merge("Content-Type" => "application/json", "Accept" => "application/json, text/event-stream")
    assert_response :success
    JSON.parse(JSON.parse(response.body).dig("result", "content", 0, "text")).fetch("incidents")
  end

  def not_reporting(rows)
    rows.select { |row| row.values.grep(String).any? { |v| v.match?(NOT_REPORTING) } }
  end

  def not_reporting_incidents(app) = not_reporting(rest_incidents(app))

  def assert_one_open_not_reporting(app, message = nil)
    found = not_reporting_incidents(app)
    assert_equal 1, found.size, message || "expected exactly one \"not reporting\" incident for #{app.name}"
    assert found.first["open"], "the \"not reporting\" incident is open"
    found.first
  end

  def assert_no_not_reporting(app, message = nil)
    assert_empty not_reporting_incidents(app), message || "#{app.name} must have no \"not reporting\" incident"
  end

  def page(path)
    sign_in
    get path
    assert_response :success
    Nokogiri::HTML(response.body)
  end

  def overview(app) = page("/apps/#{app.id}")
  def alerts_page(app) = page("/apps/#{app.id}/alerts")
  def text_of(nodes) = nodes.map { |n| n.text.squish }
end

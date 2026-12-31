# Loaded by scripts that run in their own Rails process (a "restarted" server,
# or one run of cron) against a scratch database.
require "json"
require "rake"
require "active_support/testing/time_helpers"
require_relative "payloads"

class Scenario
  include ActiveSupport::Testing::TimeHelpers

  NOT_REPORTING = /not[ _\-]reporting/i

  def initialize
    Rails.application.load_tasks
    @http = ActionDispatch::Integration::Session.new(Rails.application)
  end

  def at(time) = travel_to(time)

  def report(app, kind)
    @http.post "/api/v1/ingest", params: NotReportingPayloads.document(kind).to_json,
                                 headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    raise "ingest failed: #{@http.response.status}" unless @http.response.status == 202
  end

  def evaluate_alerts
    task = Rake::Task["rubyapm:alerts"]
    task.reenable
    task.invoke
  end

  # As the REST incident list returns them.
  def not_reporting(app)
    user = User.find_or_create_by!(email: "scenario@example.com") { |u| u.role = "member" }
    token = ApiToken.issue!(kind: "personal", user: user, name: "scenario").token
    @http.get "/api/v1/apps/#{app.id}/incidents", headers: { "Authorization" => "Bearer #{token}" }
    JSON.parse(@http.response.body).fetch("incidents")
        .select { |row| row.values.grep(String).any? { |v| v.match?(NOT_REPORTING) } }
  end

  def result(data) = puts("RESULT #{data.to_json}")
end

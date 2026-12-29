# Reference page for the REST API. Endpoint descriptions and parameters come
# from the MCP tool definitions the endpoints are built on, so they stay in step.
class ApiDocsController < ApplicationController
  # [path, MCP tool, path parameters]
  ENDPOINTS = [
    ["/api/v1/apps", "apm_list_apps", []],
    ["/api/v1/apps/:app/overview", "apm_app_overview", %w[app]],
    ["/api/v1/apps/:app/timeseries", "apm_timeseries", %w[app]],
    ["/api/v1/apps/:app/transactions", "apm_transactions", %w[app]],
    ["/api/v1/apps/:app/transaction?name=…", "apm_transaction_detail", %w[app]],
    ["/api/v1/apps/:app/traces/:id", "apm_trace", %w[app trace_id]],
    ["/api/v1/apps/:app/sql", "apm_sql", %w[app]],
    ["/api/v1/apps/:app/sql/:key", "apm_sql_statement", %w[app key]],
    ["/api/v1/apps/:app/slow_queries", "apm_slow_queries", %w[app]],
    ["/api/v1/apps/:app/errors", "apm_errors", %w[app fingerprint]],
    ["/api/v1/apps/:app/errors/:fingerprint", "apm_errors", %w[app fingerprint]],
    ["/api/v1/apps/:app/external", "apm_external_services", %w[app]],
    ["/api/v1/apps/:app/deployments", "apm_deployments", %w[app deployment]],
    ["/api/v1/apps/:app/deployments/:id", "apm_deployments", %w[app deployment]],
    ["/api/v1/apps/:app/incidents", "apm_incidents", %w[app]]
  ].freeze

  def show
    @base = "#{request.base_url}#{request.script_name}"
    @endpoints = ENDPOINTS.map do |path, tool, path_params|
      definition = McpTools::TOOLS.fetch(tool)
      query = definition[:properties].except(*path_params.map(&:to_sym))
      { path: path, title: definition[:title], description: definition[:description], params: query }
    end
  end
end

module Api
  module V1
    # The read-only REST API: the same data the dashboard and the MCP tools
    # show, as JSON. Every endpoint maps to one MCP tool (McpTools), so the two
    # never drift apart. Callers send a user's API key (account page) or an
    # OAuth access token as `Authorization: Bearer …`.
    class DataController < ActionController::API
      # GET path (relative to /api/v1) => [MCP tool, path params it takes]
      ENDPOINTS = {
        apps: "apm_list_apps",
        overview: "apm_app_overview",
        timeseries: "apm_timeseries",
        transactions: "apm_transactions",
        transaction: "apm_transaction_detail",
        trace: "apm_trace",
        sql: "apm_sql",
        slow_queries: "apm_slow_queries",
        sql_statement: "apm_sql_statement",
        errors: "apm_errors",
        error: "apm_errors",
        external: "apm_external_services",
        deployments: "apm_deployments",
        deployment: "apm_deployments",
        incidents: "apm_incidents"
      }.freeze
      # Query parameters each tool understands (path params are added below).
      QUERY_PARAMS = %w[range from to type transaction name query sort limit table max_segments minutes].freeze

      before_action :authenticate
      rate_limit to: 600, within: 1.minute, by: -> { @token.id },
                 with: -> { render json: { error: "too_many_requests" }, status: :too_many_requests }

      ENDPOINTS.each_key do |action|
        define_method(action) { respond(ENDPOINTS.fetch(action)) }
      end

      private

      def respond(tool)
        args = request.query_parameters.slice(*QUERY_PARAMS)
        args["app"] = params[:app_id] if params[:app_id]
        args["trace_id"] = params[:id] if action_name == "trace"
        args["key"] = params[:key] if params[:key]
        args["fingerprint"] = params[:fingerprint] if params[:fingerprint]
        args["deployment"] = params[:id] if action_name == "deployment"
        render json: McpTools.new(args).call(tool)
      rescue McpTools::ToolError => e
        render json: { error: e.message }, status: e.message.start_with?("No ") ? :not_found : :bad_request
      rescue ActiveRecord::RecordNotFound
        render json: { error: "not found" }, status: :not_found
      end

      def authenticate
        @token = ApiToken.authenticate(request.authorization.to_s[/\ABearer (.+)\z/, 1])
        return if @token

        response.set_header("WWW-Authenticate", %(Bearer realm="RubyAPM"))
        render json: { error: "unauthorized", error_description: "Send a RubyAPM API key: Authorization: Bearer rapm_pat_…" },
               status: :unauthorized
      end
    end
  end
end

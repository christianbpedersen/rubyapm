module Api
  module V1
    # The REST API: the data the dashboard shows, as JSON. The endpoints in
    # ENDPOINTS each map to one MCP tool (McpTools), so the two never drift
    # apart; error events and status changes are REST only. Callers send a
    # user's API key (account page) or an OAuth access token as
    # `Authorization: Bearer …`. Writing needs a key with write access.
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

      EVENTS_PER_PAGE = 20
      MAX_EVENTS_PER_PAGE = 100

      before_action :authenticate
      rate_limit to: 600, within: 1.minute, by: -> { @token.id },
                 with: -> { render json: { error: "too_many_requests" }, status: :too_many_requests }

      ENDPOINTS.each_key do |action|
        define_method(action) { respond(ENDPOINTS.fetch(action)) }
      end

      # Newest first. The cursor is the last event's (time, row id), so events
      # arriving while a client pages through cannot shift or repeat any.
      def error_events
        group = find_group or return
        limit = (request.query_parameters["limit"].presence || EVENTS_PER_PAGE).to_s.to_i.clamp(1, MAX_EVENTS_PER_PAGE)
        scope = ErrorEvent.where(app_id: group.app_id, fingerprint: group.fingerprint)
        if (cursor = request.query_parameters["cursor"].presence)
          micros, id = cursor.to_s.match(/\A(\d{1,17})-(\d{1,18})\z/)&.captures
          return render_error("cursor must be a next_cursor value from this list", :bad_request) unless micros

          scope = scope.where("(ts, id) < (?, ?)", Time.at(Rational(micros.to_i, 1_000_000)).utc, id.to_i)
        end

        events = scope.order(ts: :desc, id: :desc).limit(limit + 1).to_a
        page = events.first(limit)
        next_cursor = "#{(page.last.ts.to_r * 1_000_000).to_i}-#{page.last.id}" if events.size > limit
        render json: { events: page.map { |e| event_summary(e) }, next_cursor: next_cursor }
      end

      def error_event
        app = find_app or return
        id = params[:id].to_s.delete("-").downcase
        event = ErrorEvent.find_by(app_id: app.id, event_id: id) if id.match?(/\A\h{32}\z/)
        return render_error("No such event in this app", :not_found) unless event

        # Everything the agent sent, under the server's id and time, plus the host,
        # release and environment.
        render json: event.data.except("id", "ts").merge(id: event.event_id, fingerprint: event.fingerprint, at: event.ts.iso8601(3), host: event.hostname,
                                                         release: event.revision, environment: event.environment)
      end

      def update_error
        return render_error("This key is read-only; create one with write access on the account page", :forbidden) unless @token.write_access?

        group = find_group or return
        status = params[:status]
        return render_error("status must be one of #{ErrorGroup::STATUSES.join(', ')}", :bad_request) unless ErrorGroup::STATUSES.include?(status)

        group.change_status!(status, by: @token.user)
        render json: { fingerprint: group.fingerprint, error_class: group.error_class, status: group.status }
      end

      private

      # Exact id or name only. McpTools also accepts part of a name, which is
      # too loose here: a write must not land on a different app.
      def find_app
        ref = params[:app_id].to_s
        app = App.find_by(id: ref.to_i.to_s == ref ? ref.to_i : nil) || App.find_by(name: ref) ||
              App.where("lower(name) = ?", ref.downcase).order(:id).first
        render_error("No app #{ref.inspect}", :not_found) unless app
        app
      end

      def find_group
        app = find_app or return
        group = ErrorGroup.find_by(app_id: app.id, fingerprint: params[:fingerprint])
        render_error("No such error in this app", :not_found) unless group
        group
      end

      # The list leaves out the backtrace and shortens the message.
      def event_summary(event)
        data = event.data
        { id: event.event_id, at: event.ts.iso8601(3), class: data["class"], message: data["message"].to_s.truncate(300),
          tx_type: data["tx_type"], tx: data["tx"], uri: data["uri"], handled: data["handled"], host: event.hostname }
      end

      def render_error(message, status)
        render json: { error: message }, status: status
      end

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

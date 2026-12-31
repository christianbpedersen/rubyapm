# One description of the REST API, rendered three ways: the HTML reference
# page, Markdown (/docs/api.md and /llms.txt, for AI agents) and an OpenAPI
# 3.1 document. Descriptions and parameters come from the MCP tool
# definitions each endpoint is built on, so all of them stay in step.
# Endpoints without a tool carry their own definition.
module ApiDocs
  # path_params: {placeholder => tool argument}; omit: tool arguments another
  # endpoint covers (e.g. the error list does not take a fingerprint).
  Endpoint = Struct.new(:path, :tool, :own_definition, :path_params, :required_query, :omit, keyword_init: true) do
    def definition = own_definition || McpTools::TOOLS.fetch(tool)
    def title = definition[:title]
    def description = ApiDocs.restify(definition[:description])

    # Query parameters: the tool's arguments minus those taken from the path.
    def query_params
      definition[:properties].reject { |name, _| path_params.value?(name.to_s) || Array(omit).include?(name.to_s) }
    end
  end

  EVENT_LIST = {
    title: "Error events",
    description: "The stored occurrences of one error group, newest first, without backtraces and with messages shortened; " \
                 "GET /apps/{app}/events/{id} returns one in full. Returns `events` and `next_cursor`: pass it as " \
                 "`cursor` for the next page; null means there are no more. At most #{Ingestor::MAX_EVENTS_PER_GROUP_PER_HOUR} events " \
                 "per group per hour are stored, so there can be fewer than the group's occurrence count.",
    properties: {
      limit: { type: "integer", minimum: 1, maximum: 100, description: "Events per page (default 20)" },
      cursor: { type: "string", description: "`next_cursor` of the previous page" }
    }
  }.freeze
  EVENT = {
    title: "Error event",
    description: "One occurrence of an error in full: class, message, whole backtrace, transaction, request path, " \
                 "whether it was handled, host, release (the deployed revision), environment, " \
                 "and its group's fingerprint. `release` and `environment` are null when the event has none.",
    properties: {}
  }.freeze

  # The one write. It is listed apart from ENDPOINTS, which are all GETs.
  STATUS_UPDATE = {
    path: "/apps/{app}/errors/{fingerprint}",
    title: "Change error status",
    description: "Resolve, ignore or reopen an error group. Needs an API key with write access; the change is " \
                 "recorded in the group's history under the key's user. Send `status` in a JSON body. Setting " \
                 "the status a group already has records nothing."
  }.freeze

  ENDPOINTS = [
    Endpoint.new(path: "/apps", tool: "apm_list_apps", path_params: {}, required_query: []),
    Endpoint.new(path: "/apps/{app}/overview", tool: "apm_app_overview", path_params: { "app" => "app" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/timeseries", tool: "apm_timeseries", path_params: { "app" => "app" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/transactions", tool: "apm_transactions", path_params: { "app" => "app" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/transaction", tool: "apm_transaction_detail", path_params: { "app" => "app" }, required_query: %w[name]),
    Endpoint.new(path: "/apps/{app}/traces/{id}", tool: "apm_trace", path_params: { "app" => "app", "id" => "trace_id" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/sql", tool: "apm_sql", path_params: { "app" => "app" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/sql/{key}", tool: "apm_sql_statement", path_params: { "app" => "app", "key" => "key" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/slow_queries", tool: "apm_slow_queries", path_params: { "app" => "app" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/errors", tool: "apm_errors", path_params: { "app" => "app" }, required_query: [], omit: %w[fingerprint]),
    Endpoint.new(path: "/apps/{app}/errors/{fingerprint}", tool: "apm_errors", path_params: { "app" => "app", "fingerprint" => "fingerprint" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/errors/{fingerprint}/events", own_definition: EVENT_LIST, path_params: { "app" => "app", "fingerprint" => "fingerprint" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/events/{id}", own_definition: EVENT, path_params: { "app" => "app", "id" => "event_id" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/external", tool: "apm_external_services", path_params: { "app" => "app" }, required_query: []),
    Endpoint.new(path: "/apps/{app}/deployments", tool: "apm_deployments", path_params: { "app" => "app" }, required_query: [], omit: %w[deployment minutes]),
    Endpoint.new(path: "/apps/{app}/deployments/{id}", tool: "apm_deployments", path_params: { "app" => "app", "id" => "deployment" }, required_query: [], omit: %w[limit]),
    Endpoint.new(path: "/apps/{app}/incidents", tool: "apm_incidents", path_params: { "app" => "app" }, required_query: [])
  ].freeze

  # Tool descriptions refer to each other by MCP tool name; in REST docs,
  # refer to the endpoint instead.
  TOOL_PATHS = {
    "apm_list_apps" => "GET /apps", "apm_app_overview" => "GET /apps/{app}/overview",
    "apm_transactions" => "GET /apps/{app}/transactions", "apm_transaction_detail" => "GET /apps/{app}/transaction",
    "apm_sql_statement" => "GET /apps/{app}/sql/{key}", "apm_slow_queries" => "GET /apps/{app}/slow_queries",
    "apm_sql" => "GET /apps/{app}/sql", "apm_deployments" => "GET /apps/{app}/deployments"
  }.freeze

  PATH_PARAM_DOCS = {
    "app" => "App id or name (URL-encoded), from GET /apps",
    "id" => nil, "key" => "Statement key, from GET /apps/{app}/sql or /slow_queries",
    "fingerprint" => "Error group fingerprint, from GET /apps/{app}/errors"
  }.freeze

  # Tool arguments whose MCP schema has no description.
  PARAM_FALLBACKS = { "transaction" => "Transaction name, e.g. OrdersController#create", "table" => "Table name" }.freeze

  module_function

  # One sentence-terminated description for a query parameter.
  def param_description(name, spec)
    text = restify(spec[:description]).presence || PARAM_FALLBACKS[name.to_s] || ""
    text = "#{text}." unless text.empty? || text.end_with?(".")
    text += " One of: #{spec[:enum].map { |v| "`#{v}`" }.join(', ')}." if spec[:enum]
    text += " #{spec[:minimum]}–#{spec[:maximum]}." if spec[:minimum]
    text.strip
  end

  def restify(text)
    TOOL_PATHS.sort_by { |name, _| -name.length }.reduce(text.to_s) { |t, (name, path)| t.gsub(name, path) }
  end

  def path_param_description(endpoint, name)
    return PATH_PARAM_DOCS[name] if PATH_PARAM_DOCS[name]
    return "Event id, from GET /apps/{app}/errors/{fingerprint}/events" if endpoint.path_params[name] == "event_id"
    endpoint.tool == "apm_trace" ? "Trace id, from GET /apps/{app}/transaction (slowest_traces)" : "Deployment id or revision prefix, from GET /apps/{app}/deployments"
  end

  def markdown(base)
    api = "#{base}/api/v1"
    out = +<<~MD
      # RubyAPM REST API

      > JSON API for RubyAPM, an application performance monitor for Rails apps: per-minute
      > throughput, response times (avg, p50/p95/p99), time per layer (Ruby, views, ActiveRecord, database,
      > GraphQL, external APIs, cache), SQL statements and slow queries with EXPLAIN plans, errors, external
      > services, deployments and alert incidents, for each monitored app. Error statuses can be changed; all else is read.

      Base URL: `#{api}`
      OpenAPI 3.1: `#{api}/openapi.json`
      MCP server (same data, for AI assistants): `#{base}/mcp` (OAuth or an API key)

      ## Authentication

      Every request needs a RubyAPM API key in the `Authorization` header. Each user creates their own keys
      on their account page (`#{base}/account`). Keys see every app. They are read-only unless created with write access, which `PATCH` needs.
      OAuth access tokens are always read-only.

      ```
      curl -H "Authorization: Bearer rapm_pat_..." #{api}/apps
      ```

      ## Conventions

      - `GET` reads; the only write is `PATCH` on an error's status. Responses are JSON objects (or an array for `GET /apps`).
      - `{app}` is an app's numeric id or its name, URL-encoded. Call `GET /apps` first to find apps.
      - Time window: `range` = `#{Metrics::RANGES.keys.join('`, `')}` (default `1h`), ending now; or `from` and `to` as ISO 8601 timestamps (at most 31 days).
      - `type` = `web` (requests, default) or `job` (background jobs).
      - Durations are milliseconds; `rpm` is calls per minute; `*_pct` values are percentages.
      - Responses carry `url` fields linking to the matching dashboard page.
      - Errors: `{"error": "..."}` with `400` (bad parameter), `401` (missing or invalid key), `403` (read-only key on `PATCH`), `404` (unknown app, transaction, trace, statement, error, event or deployment) or `429` (more than 600 requests per minute per key).

      ## Endpoints
    MD
    ENDPOINTS.each do |e|
      out << "\n### GET #{e.path}\n\n#{e.title}. #{e.description}\n\n"
      path_names = e.path.scan(/\{(\w+)\}/).flatten
      path_names.each { |n| out << "- `#{n}` (path, required): #{path_param_description(e, n)}\n" }
      e.query_params.each do |name, spec|
        required = e.required_query.include?(name.to_s) ? "required" : "optional"
        out << "- `#{name}` (query, #{spec[:type]}, #{required}): #{param_description(name, spec)}\n"
      end
    end
    out << "\n### PATCH #{STATUS_UPDATE[:path]}\n\n#{STATUS_UPDATE[:title]}. #{STATUS_UPDATE[:description]}\n\n"
    STATUS_UPDATE[:path].scan(/\{(\w+)\}/).flatten.each { |n| out << "- `#{n}` (path, required): #{PATH_PARAM_DOCS.fetch(n)}\n" }
    out << "- `status` (body, string, required): One of: #{ErrorGroup::STATUSES.map { |s| "`#{s}`" }.join(', ')}.\n"
    out << <<~MD

      ## Examples

      ```
      # Which endpoints are slowest over the last day?
      curl -H "Authorization: Bearer $RUBYAPM_KEY" "#{api}/apps/1/transactions?range=24h&sort=p95&limit=10"

      # Where does one endpoint spend its time? (names contain # and /, so URL-encode them)
      curl -H "Authorization: Bearer $RUBYAPM_KEY" "#{api}/apps/1/transaction?name=OrdersController%23create"

      # Did a deploy make things slower?
      curl -H "Authorization: Bearer $RUBYAPM_KEY" "#{api}/apps/1/deployments/abc1234?minutes=60"

      # Resolve an error (needs a key with write access)
      curl -X PATCH -H "Authorization: Bearer $RUBYAPM_WRITE_KEY" -H "Content-Type: application/json" \\
        -d '{"status":"resolved"}' "#{api}/apps/1/errors/FINGERPRINT"
      ```
    MD
    out
  end

  def openapi(base)
    error = { "$ref" => "#/components/schemas/Error" }
    responses = {
      "400" => { description: "Bad parameter", content: { "application/json" => { schema: error } } },
      "401" => { description: "Missing or invalid API key", content: { "application/json" => { schema: error } } },
      "404" => { description: "Not found", content: { "application/json" => { schema: error } } },
      "429" => { description: "More than 600 requests a minute for this key", content: { "application/json" => { schema: error } } }
    }
    paths = ENDPOINTS.to_h do |e|
      params = e.path.scan(/\{(\w+)\}/).flatten.map do |n|
        { name: n, in: "path", required: true, description: path_param_description(e, n), schema: { type: n == "id" && e.tool == "apm_trace" ? "integer" : "string" } }
      end
      params += e.query_params.map do |name, spec|
        schema = spec.slice(:type, :enum, :minimum, :maximum)
        { name: name.to_s, in: "query", required: e.required_query.include?(name.to_s), description: param_description(name, spec).presence, schema: schema }.compact
      end
      [e.path, { get: {
        operationId: e.path.delete_prefix("/").gsub(/[{}]/, "").tr("/", "_").then { |id| id.empty? ? "apps" : id },
        summary: e.title, description: e.description, parameters: params,
        responses: { "200" => { description: "OK", content: { "application/json" => { schema: { type: e.path == "/apps" ? "array" : "object" } } } } }.merge(responses)
      } }]
    end
    paths[STATUS_UPDATE[:path]][:patch] = status_update_operation(paths[STATUS_UPDATE[:path]][:get][:parameters], responses, error)
    {
      openapi: "3.1.0",
      info: { title: "RubyAPM REST API", version: "1", description: "Application performance data for monitored Rails apps, as in the RubyAPM dashboard. Read-only except for error status.",
              "x-docs-markdown": "#{base}/docs/api.md" },
      servers: [{ url: "#{base}/api/v1" }],
      security: [{ apiKey: [] }],
      components: {
        securitySchemes: { apiKey: { type: "http", scheme: "bearer", description: "A RubyAPM API key (rapm_pat_…) from the account page" } },
        schemas: { Error: { type: "object", properties: { error: { type: "string" } }, required: ["error"] } }
      },
      paths: paths
    }
  end
  def status_update_operation(get_params, responses, error)
    status = { type: "string", enum: ErrorGroup::STATUSES }
    {
      operationId: "update_apps_app_errors_fingerprint",
      summary: STATUS_UPDATE[:title], description: STATUS_UPDATE[:description],
      parameters: get_params.select { |p| p[:in] == "path" },
      requestBody: { required: true, content: { "application/json" => { schema: { type: "object", properties: { status: status }, required: ["status"] } } } },
      responses: { "200" => { description: "The group's fingerprint, class and status", content: { "application/json" => { schema: { type: "object" } } } } }
        .merge(responses, "403" => { description: "The key is read-only", content: { "application/json" => { schema: error } } })
    }
  end
end

require "test_helper"

# The REST API, authenticated with a user's API key.
class RestApiTest < ActionDispatch::IntegrationTest
  include AgentHelpers

  setup do
    RubyAPM.reset!
    RubyAPM.config.app_name = "Shop"
    RubyAPM.config.trace_threshold = 0
    RubyAPM.config.slow_query_threshold = 50
    RubyAPM.config.revision = "abc1234"
    @shop = App.create!(name: "Shop", api_key: "nf_test")
    @user = User.create!(email: "api@example.com", role: "member")
    @key = ApiToken.issue!(kind: "personal", user: @user, name: "script").token
  end

  def api(path, key: @key)
    get "/api/v1#{path}", headers: { "Authorization" => ("Bearer #{key}" if key) }.compact
    response.media_type == "application/json" ? JSON.parse(response.body) : nil
  end

  test "requires a live API key" do
    api("/apps", key: nil)
    assert_response :unauthorized
    assert_match "Bearer", response.headers["WWW-Authenticate"]
    api("/apps", key: "rapm_pat_nope")
    assert_response :unauthorized
    refresh = ApiToken.issue!(kind: "refresh", user: @user, oauth_client: OauthClient.create!(name: "c", redirect_uris: ["https://c.example/cb"])).token
    api("/apps", key: refresh)
    assert_response :unauthorized, "refresh tokens are not API credentials"
    ApiToken.where(kind: "personal").update_all(expires_at: 1.minute.ago)
    api("/apps")
    assert_response :unauthorized
  end

  test "every endpoint answers from ingested data" do
    20.times do |i|
      fake_request("OrdersController#index", duration_ms: 100 + i,
                   sql: [["SELECT * FROM orders WHERE id = #{i}", 2, 12], ["SELECT * FROM orders WHERE status = 'open'", 80, 1]],
                   http: "api.stripe.com")
    end
    fake_request("OrdersController#show", duration_ms: 20, error: ArgumentError.new("bad id 7"))
    flush!
    travel 3.minutes

    assert_equal ["Shop"], api("/apps").map { |a| a["name"] }
    assert_equal 21, api("/apps/Shop/overview")["web"]["requests"]
    assert_equal 21, api("/apps/#{@shop.id}/overview")["web"]["requests"], "by id too"
    assert api("/apps/Shop/timeseries?range=1h")["points"].any?
    assert_equal ["OrdersController#show"], api("/apps/Shop/transactions?sort=errors&limit=1")["transactions"].map { |t| t["name"] }

    detail = api("/apps/Shop/transaction?name=#{CGI.escape('OrdersController#index')}")
    assert_equal 20, detail["summary"]["requests"]
    trace_id = detail["slowest_traces"].first["trace_id"]
    assert_equal "OrdersController#index", api("/apps/Shop/traces/#{trace_id}?max_segments=10")["transaction"]

    key = api("/apps/Shop/slow_queries")["statements"].first["key"]
    assert_equal key, api("/apps/Shop/sql/#{key}")["key"]
    assert api("/apps/Shop/sql?table=orders")["statements"].any?

    fp = api("/apps/Shop/errors")["errors"].first["fingerprint"]
    assert_equal "ArgumentError", api("/apps/Shop/errors/#{fp}")["error_class"]
    assert_equal "api.stripe.com", api("/apps/Shop/external")["hosts"].first["host"]
    assert_equal "abc1234", api("/apps/Shop/deployments")["deployments"].first["revision"]
    assert_equal "abc1234", api("/apps/Shop/deployments/abc")["deployment"]["revision"]
    assert api("/apps/Shop/incidents")["policies"].any?
  end

  test "error events carry the host they happened on" do
    fake_request("OrdersController#show", duration_ms: 20, error: ArgumentError.new("bad id 7"))
    flush!

    fp = api("/apps/Shop/errors")["errors"].first["fingerprint"]
    listed = api("/apps/Shop/errors/#{fp}/events")["events"].first
    host = ErrorEvent.find_by!(app_id: @shop.id).hostname
    assert host.present?
    assert_equal host, listed["host"]
    assert_equal host, api("/apps/Shop/events/#{listed['id']}")["host"]
  end

  test "errors are JSON with the right status" do
    body = api("/apps/nothing-like-it/overview")
    assert_response :not_found
    assert_match "No app", body["error"]
    api("/apps/Shop/overview?range=2w")
    assert_response :bad_request
    api("/apps/Shop/transaction")
    assert_response :bad_request
    api("/apps/Shop/traces/999999")
    assert_response :not_found
  end

  test "the API docs are public, in HTML, Markdown and OpenAPI" do
    get "/docs/api"
    assert_response :success
    ApiDocs::ENDPOINTS.each { |e| assert_includes response.body, "/api/v1#{e.path}" }
    assert_select "link[rel=alternate][type='text/markdown']"

    get "/docs/api.md"
    assert_response :success
    assert_equal "text/markdown", response.media_type
    md = response.body
    ApiDocs::ENDPOINTS.each { |e| assert_includes md, "### GET #{e.path}" }
    assert_includes md, "Authorization: Bearer"
    assert_includes md, "- `name` (query, string, required)"
    refute_match(/\bapm_[a-z_]+/, md, "MCP tool names are translated to REST paths")
    get "/llms.txt"
    assert_equal md, response.body

    get "/api/v1/openapi.json"
    spec = JSON.parse(response.body)
    assert_equal "3.1.0", spec["openapi"]
    assert_equal ApiDocs::ENDPOINTS.size, spec["paths"].size
    trace = spec["paths"]["/apps/{app}/traces/{id}"]["get"]
    assert_equal %w[app id max_segments], trace["parameters"].map { |p| p["name"] }
    refute spec["paths"]["/apps/{app}/errors"]["get"]["parameters"].any? { |p| p["name"] == "fingerprint" }
    assert_equal "bearer", spec["components"]["securitySchemes"]["apiKey"]["scheme"]

    sign_in
    get "/account"
    assert_select "h2", text: "API keys"
    %w[/docs/api /docs/api.md /llms.txt /api/v1/openapi.json].each { |href| assert_select "a[href='#{href}']" }
  end
end

require "test_helper"

# The REST API lists and returns error events, and can change an error group's
# status.
#
# "..." in the ticket's paths is the prefix the errors endpoints already have,
# /api/v1/apps/:app_id, so the paths are:
#   GET   /api/v1/apps/:app_id/errors/:fingerprint/events
#   GET   /api/v1/apps/:app_id/events/:id
#   PATCH /api/v1/apps/:app_id/errors/:fingerprint   (status)
#
# The ticket does not name how a key that may write is made. These tests make
# one the way a user would: on the account page's "API keys" form, choosing the
# control labelled for write (or triage) access. A key made without that choice
# is read-only.
#
# RubyAPM has no accounts that own apps (every user sees every app), so
# "another account" is tested as the scope the data does have: an error or
# event is only reachable through the app it belongs to.
class RestApiErrorEventsTest < ActionDispatch::IntegrationTest
  WRITE_LABEL = /write|triage|manage|change|resolve/i
  READ_ONLY_LABEL = /read[\s_-]*only|\Aread\z|\bno\b|\bnot\b|can't|cannot/i
  SIZE_PARAMS = %w[limit per_page page_size].freeze
  CURSOR_PARAMS = %w[cursor page offset before after page_token starting_after].freeze

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    @other = App.create!(name: "Other", api_key: "nf_other")
    @user = User.create!(email: "scripts@example.com", name: "Sam Scripter", role: "member", password: AuthHelpers::PASSWORD)
    # An ordinary key, as every key issued so far.
    @read_key = ApiToken.issue!(kind: "personal", user: @user, name: "export").token
  end

  # --- listing events ---------------------------------------------------------

  test "lists the events of one error group, and only that group's" do
    ingest(@shop, "OrderError", count: 3)
    ingest(@shop, "RefundError", count: 2)
    ingest(@other, "OrderError", count: 2, label: "other-app")
    group = group_of(@shop, "OrderError")

    body = api_get("/apps/Shop/errors/#{group.fingerprint}/events")
    assert_response :success
    items = items_in(body)
    assert_equal 3, items.size
    assert_equal event_ids(@shop, group), items.map { |e| e["id"].to_s }.uniq.map { |id| hex_id(id) }.sort
    refute_includes response.body, "RefundError"
    refute_includes response.body, "other-app"

    api_get("/apps/#{@shop.id}/errors/#{group.fingerprint}/events")
    assert_response :success, "by app id too"
  end

  test "the events list is paginated, and every event is reached exactly once" do
    ingest(@shop, "OrderError", count: 7)
    group = group_of(@shop, "OrderError")
    path = "/apps/Shop/errors/#{group.fingerprint}/events"
    params = event_list_parameters
    size = (SIZE_PARAMS & params).first || "limit"

    pages = each_page("#{path}?#{size}=3", params)

    assert_operator pages.first.size, :<=, 3, "?#{size}=3 must limit the page"
    assert pages.all? { |p| p.size <= 3 }, "page sizes: #{pages.map(&:size)}"
    ids = pages.flatten.map { |e| hex_id(e["id"].to_s) }
    assert_equal event_ids(@shop, group), ids.sort, "following the pages (query parameters #{params}) must reach every event once"
  end

  test "a long events list is not returned all at once by default" do
    ingest(@shop, "OrderError", count: 150)
    group = group_of(@shop, "OrderError")

    body = api_get("/apps/Shop/errors/#{group.fingerprint}/events")
    assert_response :success
    assert_operator items_in(body).size, :<, 150
    assert_operator items_in(body).size, :>, 0
  end

  test "events of an unknown group, or of a group through another app, are 404" do
    ingest(@shop, "OrderError", count: 1)
    group = group_of(@shop, "OrderError")

    api_get("/apps/Shop/errors/#{group.fingerprint}/events")
    assert_response :success

    api_get("/apps/Shop/errors/#{'0' * 32}/events")
    assert_response :not_found
    api_get("/apps/Other/errors/#{group.fingerprint}/events")
    assert_response :not_found
  end

  # --- one event --------------------------------------------------------------

  test "returns one event in full" do
    message = "card declined #{'x' * 400} end-of-message"
    backtrace = (1..45).map { |i| "app/services/pay.rb:#{i}:in `step_#{i}'" }
    ingest(@shop, "OrderError", count: 1, message: message, backtrace: backtrace)
    group = group_of(@shop, "OrderError")
    stored = ErrorEvent.find_by!(app_id: @shop.id)

    listed = items_in(api_get("/apps/Shop/errors/#{group.fingerprint}/events")).first
    body = api_get("/apps/Shop/events/#{listed['id']}")
    assert_response :success

    values = leaves(body)
    %w[class message tx tx_type uri].each do |key|
      assert_includes values, stored.data[key], "the event's #{key}"
    end
    assert_includes values, false, "the event's handled flag"
    assert_includes arrays(body), backtrace, "the whole backtrace"
  end

  test "an unknown event, or another app's event, is 404" do
    ingest(@shop, "OrderError", count: 1)
    group = group_of(@shop, "OrderError")
    id = items_in(api_get("/apps/Shop/errors/#{group.fingerprint}/events")).first["id"]

    api_get("/apps/Shop/events/#{id}")
    assert_response :success
    api_get("/apps/Other/events/#{id}")
    assert_response :not_found
    api_get("/apps/Shop/events/#{'f' * 32}")
    assert_response :not_found
  end

  test "reading events needs a key, and a read-only key is enough" do
    ingest(@shop, "OrderError", count: 1)
    group = group_of(@shop, "OrderError")
    list = "/apps/Shop/errors/#{group.fingerprint}/events"

    id = items_in(api_get(list, key: @read_key)).first["id"]
    assert_response :success
    api_get("/apps/Shop/events/#{id}", key: @read_key)
    assert_response :success

    [nil, "rapm_pat_nope", @shop.api_key].each do |bad|
      api_get(list, key: bad)
      assert_response :unauthorized
      api_get("/apps/Shop/events/#{id}", key: bad)
      assert_response :unauthorized
    end
  end

  # --- changing status --------------------------------------------------------

  test "PATCH with status changes it and records the key's user as the actor" do
    ingest(@shop, "OrderError", count: 1)
    ingest(@shop, "RefundError", count: 1)
    group = group_of(@shop, "OrderError")
    key = create_write_key(@user)

    %w[resolved ignored unresolved].each do |status|
      assert_difference -> { ErrorGroupStatusChange.where(error_group_id: group.id).count }, 1 do
        api_patch("/apps/Shop/errors/#{group.fingerprint}", { status: status }, key: key)
        assert_response :success
      end
      assert_equal status, group.reload.status
      change = ErrorGroupStatusChange.where(error_group_id: group.id).order(:id).last
      assert_equal [status, @user.id, "Sam Scripter"], [change.status, change.user_id, change.user_name]
    end
    assert_equal "unresolved", group_of(@shop, "RefundError").status, "other groups must not change"

    api_get("/apps/Shop/errors/#{group.fingerprint}", key: key)
    assert_response :success, "a write key can also read"
  end

  test "the actor is whoever owns the key" do
    ingest(@shop, "OrderError", count: 1)
    group = group_of(@shop, "OrderError")
    admin = User.create!(email: "ada@example.com", name: "Ada Admin", role: "admin", password: AuthHelpers::PASSWORD)
    create_write_key(@user)
    key = create_write_key(admin)

    api_patch("/apps/#{@shop.id}/errors/#{group.fingerprint}", { status: "resolved" }, key: key)
    assert_response :success
    assert_equal [admin.id], group.status_changes.pluck(:user_id)
  end

  test "an unknown or missing status is rejected and changes nothing" do
    ingest(@shop, "OrderError", count: 1)
    group = group_of(@shop, "OrderError")
    key = create_write_key(@user)

    [{ status: "closed" }, { status: "" }, {}].each do |params|
      api_patch("/apps/Shop/errors/#{group.fingerprint}", params, key: key)
      assert_includes [400, 422], response.status, "PATCH with #{params}"
    end
    assert_equal "unresolved", group.reload.status
    assert_equal 0, group.status_changes.count
  end

  test "a read-only key gets 403 on PATCH" do
    ingest(@shop, "OrderError", count: 1)
    group = group_of(@shop, "OrderError")
    client = OauthClient.create!(name: "Claude", redirect_uris: ["https://c.example/cb"])
    keys = {
      "a key issued as before" => @read_key,
      "a key created on the account page without write access" => create_key(@user, write: false),
      # OAuth consent is for read access.
      "an OAuth access token" => ApiToken.issue!(kind: "access", user: @user, oauth_client: client, expires_at: 1.hour.from_now).token
    }

    keys.each do |what, key|
      api_patch("/apps/Shop/errors/#{group.fingerprint}", { status: "resolved" }, key: key)
      assert_response :forbidden, what
    end
    assert_equal "unresolved", group.reload.status
    assert_equal 0, group.status_changes.count
  end

  test "a write key gets 404 for a group that belongs to another app" do
    ingest(@shop, "OrderError", count: 1)
    group = group_of(@shop, "OrderError")
    key = create_write_key(@user)

    api_patch("/apps/Other/errors/#{group.fingerprint}", { status: "resolved" }, key: key)
    assert_response :not_found
    assert_equal "unresolved", group.reload.status

    # The same request through the owning app works, so the 404 was the scope.
    api_patch("/apps/Shop/errors/#{group.fingerprint}", { status: "resolved" }, key: key)
    assert_response :success
  end

  test "PATCH needs a live API key; a browser session or ingest key is not one" do
    ingest(@shop, "OrderError", count: 1)
    group = group_of(@shop, "OrderError")
    path = "/apps/Shop/errors/#{group.fingerprint}"

    sign_in(email: @user.email)
    [nil, "rapm_pat_nope", @shop.api_key].each do |bad|
      api_patch(path, { status: "resolved" }, key: bad)
      assert_response :unauthorized
    end

    key = create_write_key(@user)
    ApiToken.where(user: @user).update_all(expires_at: 1.minute.ago)
    api_patch(path, { status: "resolved" }, key: key)
    assert_response :unauthorized
    assert_equal "unresolved", group.reload.status
  end

  # --- documentation ----------------------------------------------------------

  test "the OpenAPI document describes the new endpoints" do
    paths = openapi["paths"]

    assert paths.dig("/apps/{app}/errors/{fingerprint}/events", "get"), "events list missing: #{paths.keys}"
    assert paths.dig("/apps/{app}/events/{id}", "get"), "single event missing: #{paths.keys}"
    assert paths.dig("/apps/{app}/errors/{fingerprint}", "get"), "the error group GET must stay"
    patch = paths.dig("/apps/{app}/errors/{fingerprint}", "patch")
    assert patch, "PATCH missing"

    inputs = patch.slice("parameters", "requestBody").to_json
    assert_includes inputs, "status"
    %w[unresolved resolved ignored].each { |s| assert_includes patch.to_json + openapi["components"].to_json, s }
    assert patch["responses"].key?("403"), "PATCH documents 403"
    assert patch["responses"].key?("404"), "PATCH documents 404"
  end

  test "/docs/api.md describes the new endpoints" do
    get "/docs/api.md"
    assert_response :success
    md = response.body

    assert_match(%r{^### GET /apps/\{app\}/errors/\{fingerprint\}/events$}, md)
    assert_match(%r{^### GET /apps/\{app\}/events/\{id\}$}, md)
    assert_match(%r{^### PATCH /apps/\{app\}/errors/\{fingerprint\}$}, md)
    section = md[%r{^### PATCH /apps/\{app\}/errors/\{fingerprint\}$.*?(?=^##|\z)}m]
    assert_includes section, "status"
    assert_includes md, "403"
    refute_includes md, "Only `GET`", "the API is no longer read-only"
  end

  private

  # --- data -------------------------------------------------------------------

  # Sends +count+ occurrences of one error through the ingest API, as the agent
  # does: the counted errors row plus one event each.
  def ingest(app, error_class, count:, label: app.name, message: nil, backtrace: nil)
    now = Time.now.to_f
    message ||= "#{label}: #{error_class} happened"
    backtrace ||= ["app/models/#{error_class.underscore}.rb:3"]
    base = { "tx_type" => "web", "tx" => "Orders#create", "class" => error_class, "message" => message,
             "backtrace" => backtrace, "uri" => "/orders/#{label}" }
    events = Array.new(count) do |i|
      base.merge("id" => SecureRandom.hex(16), "ts" => (now - i * 0.5).round(3), "handled" => false)
    end
    bucket = { "id" => SecureRandom.uuid, "ts" => (now.to_i / 60) * 60, "transactions" => [], "sql" => [],
               "errors" => [base.merge("count" => count, "last_at" => now, "handled" => false)], "events" => events }
    post "/api/v1/ingest", params: { "v" => 1, "app" => app.name, "buckets" => [bucket] }.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
  end

  def group_of(app, error_class) = ErrorGroup.find_by!(app_id: app.id, error_class: error_class)

  def event_ids(app, group) = ErrorEvent.where(app_id: app.id, fingerprint: group.fingerprint).pluck(:event_id).sort

  # The id the API gave, as the agent's 32-hex event id when it is one
  # written as a UUID; anything else is left to fail the comparison.
  def hex_id(id) = id.delete("-").downcase

  # --- requests ---------------------------------------------------------------

  def bearer(key) = key ? { "Authorization" => "Bearer #{key}" } : {}

  def parsed
    JSON.parse(response.body) if response.media_type == "application/json"
  end

  def api_get(path, key: @read_key)
    get(path.start_with?("http", "/api/") ? path : "/api/v1#{path}", headers: bearer(key))
    parsed
  end

  def api_patch(path, params, key:)
    patch "/api/v1#{path}", params: params.to_json, headers: bearer(key).merge("Content-Type" => "application/json")
    parsed
  end

  def items_in(body)
    items = body.is_a?(Array) ? body : body.to_h["events"]
    assert_kind_of Array, items, "expected a list of events (an array, or under \"events\"), got #{response.status} #{response.body.first(300)}"
    items
  end

  def openapi
    get "/api/v1/openapi.json"
    assert_response :success
    JSON.parse(response.body)
  end

  # Query parameter names the OpenAPI document gives for the events list.
  def event_list_parameters
    spec = openapi
    operation = spec.dig("paths", "/apps/{app}/errors/{fingerprint}/events", "get")
    assert operation, "the OpenAPI document does not describe the events list"
    Array(operation["parameters"]).filter_map do |p|
      p = spec.dig(*p["$ref"].delete_prefix("#/").split("/")) if p["$ref"]
      p["name"] if p["in"] == "query"
    end
  end

  # Follows the list page by page, however the server says where the next one
  # is: a Link header, a "next…" field, or a documented page/offset parameter.
  def each_page(first, params)
    pages = []
    seen = []
    url = first
    20.times do
      body = api_get(url)
      assert_response :success
      items = items_in(body)
      break if items.empty? || (items.map { |e| e["id"] } - seen).empty?

      pages << items
      seen.concat(items.map { |e| e["id"] })
      url = next_page(first, body, params, pages.size, seen.size)
      break unless url
    end
    pages
  end

  def next_page(first, body, params, pages_read, items_read)
    link = response.headers["Link"].to_s[/<([^>]+)>\s*;[^,]*rel="?next"?/, 1]
    return link if link

    fields = body.is_a?(Hash) ? body.except("events") : {}
    fields = fields.merge(*fields.values.grep(Hash))
    nexts = fields.select { |k, _| k.to_s.match?(/\Anext/i) }
    documented = (CURSOR_PARAMS & params).first
    if nexts.any?
      name, value = nexts.find { |_, v| v.present? }
      return unless value
      return value if value.to_s.start_with?("http", "/")

      suffix = name.sub(/\Anext_?/i, "")
      param = params.include?(suffix) ? suffix : (documented || suffix.presence || "cursor")
    else
      param = (%w[page offset] & params).first
      return unless param

      value = param == "page" ? pages_read + 1 : items_read
    end
    "#{first}&#{param}=#{CGI.escape(value.to_s)}"
  end

  def leaves(node)
    case node
    when Hash then node.values.flat_map { |v| leaves(v) }
    when Array then node.flat_map { |v| leaves(v) }
    else [node]
    end
  end

  def arrays(node)
    case node
    when Hash then node.values.flat_map { |v| arrays(v) }
    when Array then [node] + node.flat_map { |v| arrays(v) }
    else []
    end
  end

  # --- keys, made on the account page -----------------------------------------

  def create_write_key(user) = create_key(user, write: true)

  # Submits the "API keys" form as +user+ and returns the new key, then forgets
  # the browser session so that later requests rest on the key alone.
  def create_key(user, write:)
    reset!
    sign_in(email: user.email)
    get "/account"
    assert_response :success
    form = css_select("form[action='/account/tokens']").first
    assert form, "no API key form on the account page"

    params = form_defaults(form)
    params["name"] = write ? "triage script" : "read script"
    choose_access(form, params, write: write)
    post "/account/tokens", params: params
    assert_response :created
    token = css_select("input[value^='rapm_pat_']").first&.[]("value")
    assert token, "the new key was not shown"
    reset!
    token
  end

  # What the form sends when submitted untouched.
  def form_defaults(form)
    params = {}
    form.css("input[name]").each do |i|
      next if %w[submit button reset].include?(i["type"])
      next if %w[checkbox radio].include?(i["type"]) && !i["checked"]

      params[i["name"]] = i["value"] || (i["type"] == "checkbox" ? "on" : "")
    end
    form.css("select[name]").each do |s|
      option = s.at_css("option[selected]") || s.at_css("option")
      params[s["name"]] = option["value"] || option.text.strip
    end
    params
  end

  # Picks the control for write access, or for read-only access if the form
  # offers it explicitly (leaving a write checkbox unticked is enough).
  def choose_access(form, params, write:)
    wanted = lambda do |*texts|
      texts = texts.compact.map { |t| t.to_s.squish }.reject(&:empty?)
      read_only = texts.any? { |t| t.match?(READ_ONLY_LABEL) }
      write ? !read_only && texts.any? { |t| t.match?(WRITE_LABEL) } : read_only
    end

    form.css("select[name]").each do |select|
      option = select.css("option").find { |o| wanted.call(o.text, o["value"]) }
      return params[select["name"]] = option["value"] || option.text.strip if option
    end
    form.css("input[type=checkbox][name], input[type=radio][name]").each do |input|
      label = input.ancestors("label").first || (input["id"] && form.at_css("label[for='#{input['id']}']"))
      next unless wanted.call(label&.text, input["value"], input["name"], input["aria-label"])

      return params[input["name"]] = input["value"] || "on"
    end
    flunk "the API key form offers no write access to choose" if write
  end
end

require "test_helper"

# Each error event shows the release and environment it happened in.
#
# Events arrive through the ingest API as docs/PROTOCOL.md describes: the
# release is the document's "revision" and the environment its "env". On the
# event page each is read from the term/definition pair labelled "Release" and
# "Environment", next to Time, Handled, Host and so on.
class ErrorEventReleaseEnvironmentTest < ActionDispatch::IntegrationTest
  EVENT_PATH = "/apps/{app}/events/{id}".freeze

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    @at = Time.now.to_f - 600
    @user = sign_in
    @key = ApiToken.issue!(kind: "personal", user: @user, name: "export").token
  end

  # --- shown on the page and in the API -------------------------------------

  test "an event from a payload with revision and env shows both on its page" do
    id = ingest("revision" => "4f2a9c1", "env" => "staging")

    visit_event(id)

    assert_equal "4f2a9c1", value_of(/release/i)
    assert_equal "staging", value_of(/\Aenv/i)
  end

  test "the REST event response includes release and environment" do
    id = ingest("revision" => "4f2a9c1", "env" => "production")

    body = api_event(id)

    assert_equal "4f2a9c1", body["release"]
    assert_equal "production", body["environment"]
    # What the response already had is still there.
    assert_equal id, body["id"]
    assert_equal "web-1", body["host"]
    assert_equal "PaymentFailed", body["class"]
  end

  test "staging and production processes sharing a key, host and pid are told apart on each event" do
    staging = ingest("revision" => "aaa1111", "env" => "staging")
    production = ingest("revision" => "bbb2222", "env" => "production")

    { staging => %w[aaa1111 staging], production => %w[bbb2222 production] }.each do |id, (release, environment)|
      visit_event(id)
      assert_equal release, value_of(/release/i)
      assert_equal environment, value_of(/\Aenv/i)

      body = api_event(id)
      assert_equal [ release, environment ], body.values_at("release", "environment")
    end
  end

  test "a payload with env but no revision keeps the environment" do
    id = ingest("env" => "staging")

    visit_event(id)
    assert_equal "–", value_of(/release/i)
    assert_equal "staging", value_of(/\Aenv/i)
    assert_nulls_and_values(api_event(id), "release" => nil, "environment" => "staging")
  end

  test "a payload with revision but no env keeps the release" do
    id = ingest("revision" => "4f2a9c1")

    visit_event(id)
    assert_equal "4f2a9c1", value_of(/release/i)
    assert_equal "–", value_of(/\Aenv/i)
    assert_nulls_and_values(api_event(id), "release" => "4f2a9c1", "environment" => nil)
  end

  # --- the link to the deployment -------------------------------------------

  test "the release links to that revision's deployment" do
    # Another app deployed the same revision first; its deployment is not ours.
    other = App.create!(name: "Blog", api_key: "nf_blog")
    ingest({ "revision" => "aaa1111", "env" => "production" }, other)
    first = ingest("revision" => "aaa1111", "env" => "production")
    second = ingest("revision" => "bbb2222", "env" => "production")

    # The older event still links to its own release after the newer deploy.
    { first => "aaa1111", second => "bbb2222" }.each do |id, revision|
      assert_release_links_to_deployment(id, revision)
    end
  end

  test "a revision longer than 64 characters is cut as for deployments, so the link still works" do
    revision = "0123456789abcdef" * 5
    id = ingest("revision" => revision, "env" => "production")

    assert_equal revision.first(64), api_event(id)["release"]
    assert_release_links_to_deployment(id, revision.first(64))
  end

  # --- without them ---------------------------------------------------------

  test "an event from a payload without revision and env shows – and the API returns null" do
    # An earlier payload from the same process had both: they are not carried over.
    ingest("revision" => "4f2a9c1", "env" => "production")
    id = ingest({})

    assert_no_release_or_environment(id)
  end

  test "an event from a payload with null revision and env shows – and the API returns null" do
    id = ingest("revision" => nil, "env" => nil)

    assert_no_release_or_environment(id)
  end

  test "an event stored before this change shows – and the API returns null" do
    # The process is known to have run a release in production, which says
    # nothing about which release an event already stored came from.
    current = ingest("revision" => "4f2a9c1", "env" => "production")
    stored = ErrorEvent.find_by!(app_id: @shop.id, event_id: current)
    # A row with only the columns that existed before this change.
    old_id = SecureRandom.hex(16)
    ErrorEvent.insert_all!([ { app_id: @shop.id, event_id: old_id, fingerprint: stored.fingerprint, ts: stored.ts - 60,
                              data: stored.data.slice("tx_type", "tx", "class", "message", "backtrace", "handled", "uri")
                                                .merge("id" => old_id, "ts" => stored.ts.to_f - 60),
                              hostname: stored.hostname } ], record_timestamps: false)

    assert_no_release_or_environment(old_id)
  end

  # --- re-sending -----------------------------------------------------------

  test "re-sending a bucket after a new deploy leaves the stored event's release unchanged" do
    id = SecureRandom.hex(16)
    bucket = bucket_with(id)
    send_document(bucket, "revision" => "aaa1111", "env" => "production")
    send_document(bucket, "revision" => "bbb2222", "env" => "production")

    assert_equal "aaa1111", api_event(id)["release"]
    visit_event(id)
    assert_equal "aaa1111", value_of(/release/i)
  end

  test "an event sent again in a bucket the server has not seen keeps its first release and environment" do
    id = SecureRandom.hex(16)
    send_document(bucket_with(id), "revision" => "aaa1111", "env" => "staging")
    send_document(bucket_with(id), "revision" => "bbb2222", "env" => "production")

    assert_equal %w[aaa1111 staging], api_event(id).values_at("release", "environment")
    assert_equal 1, ErrorEvent.where(app_id: @shop.id, event_id: id).count
  end

  # --- API docs -------------------------------------------------------------

  test "the Markdown API docs list release and environment for the event" do
    %w[/docs/api.md /llms.txt].each do |path|
      get path
      assert_response :success
      section = response.body[/^### GET #{Regexp.escape(EVENT_PATH)}$.*?(?=^##|\z)/m]
      assert section, "#{path} should describe GET #{EVENT_PATH}"
      assert_lists_fields(section, path)
    end
  end

  test "the OpenAPI document lists release and environment for the event" do
    get "/api/v1/openapi.json"
    assert_response :success

    operation = JSON.parse(response.body).dig("paths", EVENT_PATH, "get")

    assert operation, "the OpenAPI document should describe GET #{EVENT_PATH}"
    assert_lists_fields(operation.to_json, "openapi.json")
  end

  test "the HTML API reference lists release and environment for the event" do
    get "/docs/api"
    assert_response :success

    row = css_select("tr").find { |tr| tr.css("td").first&.text.to_s.strip == "/api/v1#{EVENT_PATH}" }

    assert row, "/docs/api should list #{EVENT_PATH}"
    assert_lists_fields(row.text, "/docs/api")
  end

  private

  # --- data -----------------------------------------------------------------

  # A minute bucket holding one error and its event.
  def bucket_with(event_id)
    error = { "tx_type" => "web", "tx" => "Orders#create", "class" => "PaymentFailed", "message" => "card declined",
              "backtrace" => [ "app/models/payment.rb:12:in `charge'" ], "handled" => false, "uri" => "/orders" }
    { "id" => SecureRandom.uuid, "ts" => @at.to_i / 60 * 60, "errors" => [ error.merge("count" => 1, "last_at" => @at) ],
      "events" => [ error.merge("id" => event_id, "ts" => @at) ] }
  end

  # +process+ holds the document's "revision" and "env", or neither.
  def send_document(bucket, process, app = @shop)
    document = { "v" => 1, "app" => app.name, "host" => "web-1", "pid" => 1, "sent_at" => Time.now.to_f,
                 "booted_at" => Time.now.to_f - 900, "buckets" => [ bucket ] }.merge(process)
    post "/api/v1/ingest", params: document.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
  end

  def ingest(process, app = @shop)
    SecureRandom.hex(16).tap { |id| send_document(bucket_with(id), process, app) }
  end

  # --- reading --------------------------------------------------------------

  def visit_event(id)
    event = ErrorEvent.find_by!(app_id: @shop.id, event_id: id)
    get "/apps/#{@shop.to_param}/errors/#{event.fingerprint}/events/#{id}"
    assert_response :success
  end

  def definition_of(label)
    term = css_select("dt").find { |dt| dt.text.strip.match?(label) }
    assert term, "the event page should have an entry labelled #{label.source}"
    term.xpath("following-sibling::dd[1]").first
  end

  def value_of(label) = definition_of(label).text.squish

  def api_event(id)
    get "/api/v1/apps/#{@shop.id}/events/#{id}", headers: { "Authorization" => "Bearer #{@key}" }
    assert_response :success
    JSON.parse(response.body)
  end

  def assert_release_links_to_deployment(id, revision)
    deployment = Deployment.find_by!(app_id: @shop.id, revision: revision)
    visit_event(id)

    definition = definition_of(/release/i)
    assert_includes definition.text, revision
    link = definition.css("a[href]").first
    assert link, "the release should be a link"
    assert_equal "/apps/#{@shop.to_param}/deployments/#{deployment.id}", URI.parse(link["href"]).path

    get link["href"]
    assert_response :success
    assert_select "h1", /#{Regexp.escape(revision)}/
  end

  # The fields must be present, so a missing key does not pass for null.
  def assert_nulls_and_values(body, expected)
    expected.each do |field, value|
      assert body.key?(field), "the event response should include #{field}"
      value.nil? ? assert_nil(body[field], field) : assert_equal(value, body[field], field)
    end
  end

  def assert_no_release_or_environment(id)
    visit_event(id)
    assert_equal "–", value_of(/release/i)
    assert_equal "–", value_of(/\Aenv/i)
    assert_empty definition_of(/release/i).css("a"), "there is no release to link to"
    assert_nulls_and_values(api_event(id), "release" => nil, "environment" => nil)
  end

  def assert_lists_fields(text, where)
    assert_match(/\brelease\b/i, text, "#{where} should list release")
    assert_match(/\benvironment\b/i, text, "#{where} should list environment")
  end
end

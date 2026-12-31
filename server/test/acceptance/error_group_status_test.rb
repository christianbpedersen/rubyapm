require "test_helper"

# Error groups can be resolved, ignored and reopened.
#
# The ticket names no route or parameter for the change or the filter, so these
# tests use whatever the pages offer: they find the control by its label
# ("Resolve", "Ignore", "Reopen"/"Unresolve"; filters "Unresolved", "Resolved",
# "Ignored") and submit it the way a browser would.
class ErrorGroupStatusTest < ActionDispatch::IntegrationTest
  CHANGE_LABELS = {
    "resolved" => /\A(mark (as )?)?resolved?\b/i,
    "ignored" => /\A(mark (as )?)?ignored?\b/i,
    "unresolved" => /\A(re-?open|(mark (as )?)?unresolved?)\b/i
  }.freeze

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    ingest(@shop, "OpenOrderError", "OldBugError", "NoisyError")
    @open = group(@shop, "OpenOrderError")
    @bug = group(@shop, "OldBugError")
    @noise = group(@shop, "NoisyError")
  end

  test "a new group is unresolved" do
    assert_equal "unresolved", @open.status
  end

  test "a signed-in member resolves, ignores and reopens a group from its page" do
    sign_in(email: "m@example.com", role: "member")

    change_status(@bug, "resolved")
    assert_equal "resolved", @bug.reload.status

    change_status(@bug, "unresolved")
    assert_equal "unresolved", @bug.reload.status

    change_status(@bug, "ignored")
    assert_equal "ignored", @bug.reload.status

    change_status(@bug, "unresolved")
    assert_equal "unresolved", @bug.reload.status

    assert_equal %w[unresolved unresolved], [@open.reload.status, @noise.reload.status], "other groups must not change"
  end

  test "the errors list shows unresolved groups by default and filters by each status" do
    sign_in
    change_status(@bug, "resolved")
    change_status(@noise, "ignored")

    get errors_path(@shop)
    assert_listed @open

    { "resolved" => @bug, "ignored" => @noise, "unresolved" => @open }.each do |status, expected|
      get errors_path(@shop)
      apply_filter(status)
      assert_listed expected
    end
  end

  test "a reopened group is back on the default list" do
    sign_in
    change_status(@bug, "resolved")
    get errors_path(@shop)
    assert_listed @open, @noise

    change_status(@bug, "unresolved")
    get errors_path(@shop)
    assert_listed @open, @bug, @noise
  end

  test "an ignored group stays ignored when it occurs again" do
    sign_in
    change_status(@noise, "ignored")
    ingest(@shop, "NoisyError")

    assert_equal 2, @noise.reload.total_count
    assert_equal "ignored", @noise.status
    get errors_path(@shop)
    assert_listed @open, @bug
  end

  test "the group page shows who made a change and when" do
    changed_at = 3.days.ago
    travel_to(changed_at) do
      sign_in_as_named("alice@example.com", "Alice Resolver")
      change_status(@bug, "resolved")
    end

    reset!
    sign_in_as_named("bob@example.com", "Bob Viewer")
    get group_path(@bug)
    assert_shows_change "Alice Resolver", "alice@example.com", changed_at
  end

  test "each later change records its own author and time" do
    travel_to(10.days.ago) do
      sign_in_as_named("alice@example.com", "Alice Resolver")
      change_status(@bug, "resolved")
    end

    reset!
    changed_at = 3.days.ago
    travel_to(changed_at) do
      sign_in_as_named("bob@example.com", "Bob Reopener")
      change_status(@bug, "unresolved")
    end

    reset!
    sign_in_as_named("carol@example.com", "Carol Viewer")
    get group_path(@bug)
    assert_shows_change "Bob Reopener", "bob@example.com", changed_at
  end

  # The server has no user accounts that own apps (every signed-in user sees
  # every app), so "another account" is tested as the scope the ticket points
  # to: a group can only be changed through the app it belongs to.
  test "a group can't be changed through another app (404)" do
    other = App.create!(name: "Other", api_key: "nf_other")
    sign_in(email: "m@example.com", role: "member")

    CHANGE_LABELS.except("unresolved").each_key do |status|
      verb, path, params = change_request(@bug, status)
      assert path.start_with?("/apps/"), "expected the change to be scoped under the app, got #{path}"

      send(verb, path.sub(%r{\A/apps/[^/]+}, "/apps/#{other.to_param}"), params: params)
      assert_response :not_found
      assert_equal "unresolved", @bug.reload.status
    end
  end

  test "changing a group leaves the same error in another app alone" do
    other = App.create!(name: "Other", api_key: "nf_other")
    ingest(other, "OldBugError")
    twin = group(other, "OldBugError")
    assert_equal @bug.fingerprint, twin.fingerprint

    sign_in
    change_status(@bug, "resolved")
    assert_equal "resolved", @bug.reload.status
    assert_equal "unresolved", twin.reload.status
  end

  test "a signed-out visitor can't change a group" do
    sign_in
    verb, path, params = change_request(@bug, "resolved")
    reset!

    send(verb, path, params: params)
    assert_redirected_to "/login"
    assert_equal "unresolved", @bug.reload.status
  end

  private

  def ingest(app, *classes)
    errors = classes.map do |name|
      { "tx_type" => "web", "tx" => "Orders#create", "class" => name, "message" => "#{name} happened",
        "backtrace" => ["app/models/#{name.underscore}.rb:3"], "count" => 1, "last_at" => Time.now.to_f }
    end
    bucket = { "id" => SecureRandom.uuid, "ts" => (Time.now.to_i / 60) * 60, "transactions" => [], "sql" => [], "errors" => errors }
    Ingestor.new(app, { "v" => 1, "app" => app.name, "buckets" => [bucket] }, bytes: 1).call
  end

  def group(app, error_class) = ErrorGroup.find_by!(app_id: app.id, error_class: error_class)

  def errors_path(app) = "/apps/#{app.to_param}/errors"
  def group_path(group) = "/apps/#{group.app.to_param}/errors/#{group.fingerprint}"

  def sign_in_as_named(email, name)
    User.create!(email: email, name: name, role: "member", password: AuthHelpers::PASSWORD)
    sign_in(email: email)
  end

  def assert_listed(*expected)
    assert_response :success
    listed = [@open, @bug, @noise].select { |g| css_select("a[href*='/errors/#{g.fingerprint}']").any? }
    assert_equal expected.map(&:error_class).sort, listed.map(&:error_class).sort, "groups listed at #{request.fullpath}"
  end

  def assert_shows_change(name, email, at)
    assert_response :success
    main = css_select("main").first
    assert main.text.include?(name) || main.text.include?(email), "group page doesn't say who made the change (#{name})"

    t = at.utc
    date = [t.strftime("%Y-%m-%d"), t.strftime("%b %-d"), t.strftime("%B %-d"), t.strftime("%-d %b"), t.strftime("%-d %B")]
    when_shown = Regexp.union(*date, /\b3 ?(days?|d) ago\b/)
    assert_match when_shown, main.to_html, "group page doesn't say when the change was made"
  end

  # Changes +group+ to +status+ with the control on its page.
  def change_status(group, status)
    verb, path, params = change_request(group, status)
    send(verb, path, params: params)
    assert_operator response.status, :<, 400, "#{verb.upcase} #{path} failed"
  end

  # [verb, path, params] that the group page's control for +status+ would send.
  def change_request(group, status)
    get group_path(group)
    assert_response :success
    label = CHANGE_LABELS.fetch(status)

    css_select("main form").each do |form|
      found = submission(form, label)
      return found if found
    end
    link = css_select("main a[data-turbo-method]").find { |a| a.text.squish.match?(label) }
    return [link["data-turbo-method"].to_sym, link["href"], {}] if link

    flunk "no control to mark the group #{status} on #{request.path}"
  end

  # What submitting +form+ by the choice labelled +label+ would send, or nil.
  def submission(form, label)
    params = form.css("input[type=hidden][name]").to_h { |i| [i["name"], i["value"].to_s] }
    buttons = form.css("button, input[type=submit]").reject { |b| %w[button reset].include?(b["type"]) }
    button = buttons.find { |b| [b.text, b["value"], b["aria-label"]].any? { |s| s.to_s.squish.match?(label) } }

    unless button
      choice = form.css("select[name] option, input[type=radio][name]").find do |c|
        text = c.name == "option" ? c.text : c["value"]
        [text, c["value"]].any? { |s| s.to_s.squish.match?(label) }
      end
      return unless choice

      field = choice.name == "option" ? choice.ancestors("select").first["name"] : choice["name"]
      params[field] = choice["value"] || choice.text.strip
      button = buttons.first
    end

    params[button["name"]] = button["value"].to_s if button && button["name"]
    verb = params.delete("_method") || button&.[]("formmethod") || form["method"] || "get"
    [verb.downcase.to_sym, button&.[]("formaction") || form["action"], params]
  end

  # Follows the errors list's filter for +status+ (a link, or a GET form).
  def apply_filter(status)
    label = /\A#{status}(\s*\W?\s*\d[\d,]*\W?)?\z/i
    link = css_select("main a[href]").find { |a| a.text.squish.match?(label) }
    return get(link["href"]) if link

    css_select("main form").each do |form|
      verb, path, params = submission(form, label)
      return get(path, params: params) if verb == :get
    end
    flunk "no #{status} filter on the errors list"
  end
end

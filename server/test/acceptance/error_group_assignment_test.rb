require "test_helper"

# Error groups can be assigned to a teammate.
#
# The ticket names no route, parameter or column, so these tests use the pages
# the way a person does: the group page has a <select> listing the users (with a
# blank choice, or an "Unassign" button, to clear it), and the errors list has an
# "Assigned to me" link or button.
class ErrorGroupAssignmentTest < ActionDispatch::IntegrationTest
  setup do
    @shop = App.create!(name: "Assignments", api_key: "nf_assignments")
    @me = sign_in(email: "mo@example.com", role: "member")
    @me.update!(name: "Mo Okafor")
    @teammate = User.create!(email: "priya@example.com", name: "Priya Natarajan", role: "member",
                             password: AuthHelpers::PASSWORD)
    @payment = report_error("PaymentFailed")
    @timeout = report_error("UpstreamTimeout")
    @missing = report_error("RecordMissing")
  end

  test "a member assigns a group to a teammate, reassigns it and unassigns it from the group page" do
    assert_nil assignee_on_page(@payment)

    assign(@payment, @teammate)
    assert_equal @teammate, assignee_on_page(@payment)
    assert_nil assignee_on_page(@timeout), "only the chosen group is assigned"

    assign(@payment, @me)
    assert_equal @me, assignee_on_page(@payment)

    unassign(@payment)
    assert_nil assignee_on_page(@payment)
  end

  test "the assignment is stored on the error group and cleared by unassigning" do
    before = row(@payment)
    assign(@payment, @teammate)
    columns = columns_pointing_at(@teammate, @payment, before)
    assert columns.any?, "expected a column on error_groups to record the assignee"

    unassign(@payment)
    columns.each { |c| assert_nil row(@payment)[c], "error_groups.#{c} should be empty after unassigning" }
  end

  test "new occurrences of an error keep its assignee" do
    assign(@payment, @teammate)
    report_error("PaymentFailed")
    assert_equal 2, @payment.reload.total_count
    assert_equal @teammate, assignee_on_page(@payment)
  end

  test "the errors list shows each group's assignee" do
    assign(@payment, @teammate)
    assign(@timeout, @me)

    get errors_path
    assert_response :success
    assert_shows_assignee "PaymentFailed", @teammate
    refute_shows_assignee "PaymentFailed", @me
    assert_shows_assignee "UpstreamTimeout", @me
    refute_shows_assignee "UpstreamTimeout", @teammate
    refute_shows_assignee "RecordMissing", @me
    refute_shows_assignee "RecordMissing", @teammate
  end

  test "the Assigned to me filter lists only the signed-in user's groups" do
    assign(@payment, @me)
    assign(@timeout, @teammate)

    get errors_path
    assert_equal %w[PaymentFailed RecordMissing UpstreamTimeout], listed_errors.sort
    follow_assigned_to_me
    assert_equal %w[PaymentFailed], listed_errors

    # "Me" is whoever is looking, not whoever made the assignment.
    reset!
    sign_in(email: @teammate.email)
    get errors_path
    follow_assigned_to_me
    assert_equal %w[UpstreamTimeout], listed_errors
  end

  test "the Assigned to me filter is empty for someone with no groups" do
    assign(@payment, @teammate)
    get errors_path
    follow_assigned_to_me
    assert_empty listed_errors
  end

  # The server is single tenant and has no accounts table, so "a user of another
  # account" can only mean an id that is not one of this installation's users.
  test "assigning to someone who is not a user here is rejected" do
    assign(@payment, @teammate)
    stored = row(@payment)

    submit_assignment(@payment, (User.maximum(:id) + 1000).to_s)
    assert_operator response.status, :<, 500
    assert_equal stored, row(@payment), "an unknown user id must not change the group"
    assert_equal @teammate, assignee_on_page(@payment)
  end

  test "assigning to a user who has since been removed is rejected" do
    gone = User.create!(email: "lee@example.com", name: "Lee Park", role: "member", password: AuthHelpers::PASSWORD)
    form = assignment_form(@payment)
    before = row(@payment)
    gone_id = gone.id.to_s
    gone.destroy!

    submit(form, form[:select_name] => gone_id) # a page left open from before the removal
    assert_operator response.status, :<, 500
    assert_equal before, row(@payment)
    assert_nil assignee_on_page(@payment)
  end

  test "deleting a user unassigns their groups and nobody else's" do
    before = row(@payment)
    assign(@payment, @teammate)
    columns = columns_pointing_at(@teammate, @payment, before)
    assign(@timeout, @teammate)
    assign(@missing, @me)

    reset!
    sign_in(email: "boss@example.com", role: "admin")
    delete "/users/#{@teammate.id}"
    assert_redirected_to "/users"
    refute User.exists?(@teammate.id)

    [@payment, @timeout].each do |group|
      assert ErrorGroup.exists?(group.id), "the group itself stays"
      columns.each { |c| assert_nil row(group)[c], "error_groups.#{c} still set for a deleted user" }
      assert_nil assignee_on_page(group)
    end
    assert_equal @me, assignee_on_page(@missing)

    get errors_path
    assert_response :success
    refute_shows_assignee "PaymentFailed", @teammate
    refute_shows_assignee "UpstreamTimeout", @teammate
    assert_shows_assignee "RecordMissing", @me
  end

  private

  def report_error(error_class)
    doc = { "v" => 1, "app" => @shop.name, "buckets" => [{
      "id" => SecureRandom.uuid, "ts" => (Time.now.to_i / 60) * 60, "transactions" => [], "sql" => [],
      "errors" => [{ "tx_type" => "web", "tx" => "Orders#create", "class" => error_class, "message" => "boom",
                     "backtrace" => ["app/services/#{error_class.underscore}.rb:3"], "count" => 1,
                     "last_at" => Time.now.to_f }]
    }] }
    Ingestor.new(@shop, doc, bytes: 1).call
    ErrorGroup.find_by!(app_id: @shop.id, error_class: error_class)
  end

  def errors_path = "/apps/#{@shop.to_param}/errors"
  def group_path(group) = "#{errors_path}/#{group.fingerprint}"
  def row(group) = ErrorGroup.find(group.id).attributes

  # Columns that changed on assignment and now hold the assignee's id.
  def columns_pointing_at(user, group, before)
    row(group).select { |column, value| value != before[column] && value == user.id }.keys
  end

  def names_of(user) = [user.name, user.email].compact

  # The form on the group page whose <select> offers the users.
  def assignment_form(group)
    get group_path(group)
    assert_response :success
    css_select("form").each do |form|
      form.css("select").each do |select|
        options = select.css("option")
        next unless options.any? { |o| names_of(@me).any? { |n| o.text.include?(n) } }

        return { action: form["action"], method: form["method"].to_s.downcase, fields: hidden_fields(form),
                 select_name: select["name"], options: options.map { |o| [o.text.strip, o["value"] || o.text.strip, o.key?("selected")] } }
      end
    end
    flunk "the group page has no form with a <select> of users to assign the group to"
  end

  def hidden_fields(form)
    form.css("input[type=hidden]").to_h { |i| [i["name"], i["value"].to_s] }
  end

  def option_value(form, user)
    option = form[:options].find { |text, _, _| names_of(user).any? { |n| text.include?(n) } }
    assert option, "#{user.display_name} is not offered as an assignee"
    option[1]
  end

  # Sends the form as a browser would (_method covers PATCH and friends).
  def submit(form, values = {})
    assert_equal "post", form[:method], "changing the assignee must not be a GET"
    post form[:action], params: form[:fields].merge(values), headers: { "Referer" => "http://www.example.com#{errors_path}" }
  end

  def submit_assignment(group, value)
    form = assignment_form(group)
    submit(form, form[:select_name] => value)
  end

  def assign(group, user)
    form = assignment_form(group)
    submit(form, form[:select_name] => option_value(form, user))
    assert_includes 300..399, response.status, "expected a redirect after assigning, got #{response.status}"
  end

  def unassign(group)
    form = assignment_form(group)
    if form[:options].any? { |_, value, _| value.blank? }
      submit(form, form[:select_name] => "")
    else
      button = css_select("form").find { |f| f.css("button, input[type=submit]").any? { |b| "#{b.text} #{b['value']}".match?(/unassign/i) } }
      assert button, "no way to unassign: neither a blank choice nor an Unassign button"
      submit({ action: button["action"], method: button["method"].to_s.downcase, fields: hidden_fields(button) })
    end
    assert_includes 300..399, response.status, "expected a redirect after unassigning, got #{response.status}"
  end

  # What the group page shows as chosen (a browser shows the first option when
  # none is marked selected).
  def assignee_on_page(group)
    form = assignment_form(group)
    _, value, _ = form[:options].find { |_, _, selected| selected } || form[:options].first
    return nil if value.blank?

    User.all.find { |u| option_value_matches?(form, u, value) }
  end

  def option_value_matches?(form, user, value)
    form[:options].any? { |text, v, _| v == value && names_of(user).any? { |n| text.include?(n) } }
  end

  def error_row(error_class)
    found = css_select("table tbody tr").find { |tr| tr.css("a").any? { |a| a.text.strip == error_class } }
    assert found, "#{error_class} is not in the errors list"
    found
  end

  def listed_errors
    assert_response :success
    css_select("table tbody tr a").map { |a| a.text.strip } & %w[PaymentFailed UpstreamTimeout RecordMissing]
  end

  # Visible text plus title/alt/aria-label, so an avatar or initials with the name counts.
  def row_text(error_class)
    tr = error_row(error_class)
    [tr.text, *tr.css("[title], [alt], [aria-label]").flat_map { |e| [e["title"], e["alt"], e["aria-label"]] }].join(" ")
  end

  def assert_shows_assignee(error_class, user)
    text = row_text(error_class)
    assert names_of(user).any? { |n| text.include?(n) }, "the #{error_class} row should show #{user.display_name}"
  end

  def refute_shows_assignee(error_class, user)
    text = row_text(error_class)
    refute names_of(user).any? { |n| text.include?(n) }, "the #{error_class} row should not show #{user.display_name}"
  end

  def follow_assigned_to_me
    link = css_select("a").find { |a| a.text.squish.match?(/\AAssigned to me\b/i) }
    return get(link["href"].start_with?("?") ? "#{errors_path}#{link['href']}" : link["href"]) if link

    css_select("form").each do |form|
      next unless form["method"].to_s.casecmp?("get")

      control = form.css("button, input[type=submit], input[type=checkbox]").find do |c|
        label = c["id"] && form.css("label[for='#{c['id']}']").text
        [c.text, c["value"], label, c.ancestors("label").text].any? { |t| t.to_s.squish.match?(/\AAssigned to me\b/i) }
      end
      next unless control

      params = hidden_fields(form)
      params[control["name"]] = control["value"] || "on" if control["name"]
      return get(form["action"].presence || errors_path, params: params)
    end
    flunk "the errors list has no \"Assigned to me\" filter"
  end
end

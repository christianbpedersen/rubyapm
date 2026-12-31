require "test_helper"
require "ruby_apm"

# Error groups show the release they first and last appeared in.
#
# Documents go in through the ingest API and results are read from the
# dashboard pages. A "release link" is a link to a deployment page
# (/apps/:app_id/deployments/:id).
class ErrorGroupReleasesTest < ActionDispatch::IntegrationTest
  include AgentHelpers

  BROWSER = { "User-Agent" => "Mozilla/5.0 (Macintosh) AppleWebKit/605 Chrome/130.0 Safari/605" }.freeze

  setup do
    @shop = App.create!(name: "Releases", api_key: "nf_test")
    sign_in
  end

  test "the group page links to the deployment a group was first and last seen in, as the agent reports it" do
    RubyAPM.reset!
    RubyAPM.config.app_name = "Releases"

    %w[aaa1111 bbb2222].each do |revision|
      RubyAPM.config.revision = revision
      fake_request("OrdersController#show", duration_ms: 20, error: ArgumentError.new("bad id 7"))
      flush!
    end

    group = ErrorGroup.find_by!(app_id: @shop.id)
    assert_release_links group, %w[aaa1111 bbb2222]
  end

  test "the latest release moves forward while the first one stays" do
    ingest("aaa1111", at: 30.minutes.ago, errors: [ error("CheckoutError") ])
    group = group_for("CheckoutError")
    assert_release_links group, %w[aaa1111]

    ingest("bbb2222", at: 20.minutes.ago, errors: [ error("CheckoutError") ])
    assert_release_links group, %w[aaa1111 bbb2222]

    ingest("ccc3333", at: 10.minutes.ago, errors: [ error("CheckoutError") ])
    assert_release_links group, %w[aaa1111 ccc3333]
  end

  test "the group stores both revisions" do
    ingest("aaa1111", at: 20.minutes.ago, errors: [ error("CheckoutError") ])
    ingest("bbb2222", at: 10.minutes.ago, errors: [ error("CheckoutError") ])

    # The ticket names no columns: accept any that hold the revision string or
    # refer to the deployment, as long as their names say what they are.
    stored = group_for("CheckoutError").attributes.filter_map do |column, value|
      next unless column.match?(/revision|release|deploy/i) && value.present?

      value.is_a?(Integer) ? Deployment.find(value).revision : value
    end
    assert_equal %w[aaa1111 bbb2222], stored.sort, "expected error_groups to store the first and latest revision"
  end

  test "a late delivery of older data does not move the latest release back" do
    ingest("aaa1111", at: 30.minutes.ago, errors: [ error("CheckoutError") ])
    ingest("bbb2222", at: 10.minutes.ago, errors: [ error("CheckoutError") ])
    # An agent retrying a bucket from before the newer release reported.
    ingest("aaa1111", at: 20.minutes.ago, errors: [ error("CheckoutError") ])

    assert_release_links group_for("CheckoutError"), %w[aaa1111 bbb2222]
  end

  test "a deployment page lists only the groups first seen in that revision" do
    ingest("aaa1111", at: 30.minutes.ago, errors: [ error("OldError") ])
    ingest("bbb2222", at: 10.minutes.ago, errors: [ error("OldError"), error("NewError"), error("OtherNewError") ])

    old, new, other = %w[OldError NewError OtherNewError].map { |klass| group_for(klass) }

    visit deployment_path("bbb2222")
    assert_lists new
    assert_lists other
    refute_lists old

    visit deployment_path("aaa1111")
    assert_lists old
    refute_lists new
    refute_lists other
  end

  test "an old deployment still lists the groups it introduced" do
    ingest("aaa1111", at: 20.days.ago, errors: [ error("AncientError") ])

    visit deployment_path("aaa1111")
    assert_lists group_for("AncientError")
  end

  test "releases and deployment lists are kept apart per app" do
    other = App.create!(name: "Other", api_key: "nf_other")
    ingest("aaa1111", at: 30.minutes.ago, app: other, errors: [ error("SharedError"), error("OtherOnlyError") ])
    ingest("bbb2222", at: 20.minutes.ago, errors: [ error("SharedError") ])

    mine = group_for("SharedError")
    theirs = group_for("SharedError", app: other)
    assert_release_links mine, %w[bbb2222]
    assert_release_links theirs, %w[aaa1111], app: other

    visit deployment_path("bbb2222")
    assert_lists mine
    refute_lists theirs
    refute_lists group_for("OtherOnlyError", app: other)
  end

  test "a revision longer than the deployment record keeps still links to its deployment" do
    revision = "f" * 80
    ingest(revision, at: 10.minutes.ago, errors: [ error("CheckoutError") ])
    group = group_for("CheckoutError")
    deployment = Deployment.find_by!(app_id: @shop.id)

    visit app_error_path(@shop, group.fingerprint)
    assert_equal [ app_deployment_path(@shop, deployment) ], release_links
    visit app_deployment_path(@shop, deployment)
    assert_lists group
  end

  test "groups from documents without a revision show no release" do
    ingest("aaa1111", at: 30.minutes.ago, errors: [ error("TrackedError") ])
    ingest(nil, at: 20.minutes.ago, errors: [ error("NilRevisionError") ])
    ingest("", at: 20.minutes.ago, errors: [ error("BlankRevisionError") ])
    ingest(:absent, at: 20.minutes.ago, errors: [ error("NoRevisionKeyError") ])

    assert_release_links group_for("TrackedError"), %w[aaa1111]

    untracked = %w[NilRevisionError BlankRevisionError NoRevisionKeyError].map { |klass| group_for(klass) }
    untracked.each do |group|
      visit app_error_path(@shop, group.fingerprint)
      assert_empty release_links, "#{group.error_class} should show no release"
      assert_not_includes page_text, "aaa1111"
    end

    visit deployment_path("aaa1111")
    assert_lists group_for("TrackedError")
    untracked.each { |group| refute_lists group }
  end

  test "a group first seen without a revision is not credited to a later deployment" do
    ingest(nil, at: 30.minutes.ago, errors: [ error("PreexistingError") ])
    ingest("aaa1111", at: 10.minutes.ago, errors: [ error("PreexistingError"), error("IntroducedError") ])

    visit deployment_path("aaa1111")
    assert_lists group_for("IntroducedError")
    refute_lists group_for("PreexistingError")

    # It has been seen in aaa1111, so that is its latest release.
    assert_release_links group_for("PreexistingError"), %w[aaa1111]
  end

  private

  def error(klass)
    { "tx_type" => "web", "tx" => "Checkout#create", "class" => klass, "message" => "#{klass} happened",
      "backtrace" => [ "app/services/checkout.rb:3" ], "count" => 1 }
  end

  # One agent document with one bucket of errors, sent to the ingest API.
  # +revision+ :absent leaves the key out altogether.
  def ingest(revision, at:, errors:, app: @shop)
    minute = (at.to_i / 60) * 60
    doc = { "v" => 1, "app" => app.name, "host" => "web-1", "pid" => 1, "sent_at" => Time.now.to_f,
            "revision" => revision, "booted_at" => minute.to_f,
            "buckets" => [ { "id" => SecureRandom.uuid, "ts" => minute, "transactions" => [], "sql" => [],
                             "errors" => errors.map { |e| e.merge("last_at" => minute.to_f) } } ] }
    doc.delete("revision") if revision == :absent
    post "/api/v1/ingest", params: doc.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{app.api_key}" }
    assert_response :accepted
  end

  def group_for(klass, app: @shop)
    ErrorGroup.find_by!(app_id: app.id, error_class: klass)
  end

  def deployment_path(revision, app: @shop)
    app_deployment_path(app, Deployment.find_by!(app_id: app.id, revision: revision))
  end

  def visit(path)
    get path, headers: BROWSER
    assert_response :success, "#{path} failed"
  end

  # Paths (without query strings) of every link on the current page.
  def link_paths
    css_select("a[href]").map { |a| a["href"].split(/[?#]/).first.to_s }
  end

  # What the reader sees: chart data (deploy markers) sits in attributes.
  def page_text
    css_select("main").text
  end

  def release_links
    link_paths.grep(%r{/deployments/\d+\z}).uniq
  end

  # The group page names exactly these revisions and links to their deployments.
  def assert_release_links(group, revisions, app: @shop)
    visit app_error_path(app, group.fingerprint)
    expected = revisions.map { |r| deployment_path(r, app: app) }
    assert_equal expected.sort, release_links.sort, "release links on the #{group.error_class} page"
    revisions.each { |r| assert_includes page_text, r }
  end

  def assert_lists(group)
    assert_includes link_paths, app_error_path(group.app, group.fingerprint),
                    "expected the deployment page to list #{group.error_class}"
    assert_includes response.body, group.error_class
  end

  def refute_lists(group)
    assert_not_includes link_paths, app_error_path(group.app, group.fingerprint),
                        "expected the deployment page not to list #{group.error_class}"
  end
end

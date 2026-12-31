require "test_helper"

# The Overview's "Top errors" and the transaction page's "Errors" panels list
# only unresolved error groups.
class ErrorPanelsStatusTest < ActionDispatch::IntegrationTest
  EMPTY = "No unresolved errors in this window."
  # tx_type => transaction name
  TX = { "web" => "OrdersController#create", "job" => "ChargeCardJob" }.freeze

  setup do
    @shop = App.create!(name: "Shop", api_key: "nf_shop")
    sign_in
  end

  TX.each_key do |type|
    test "Top errors on the #{type} tab leaves out ignored and resolved groups" do
      ingest(type, "IgnoredError" => 17, "ResolvedError" => 9, "OpenError" => 2)
      change_status("IgnoredError", "ignored")
      change_status("ResolvedError", "resolved")

      assert_lists top_errors(type), "OpenError"
    end

    test "the #{type} transaction page's Errors panel leaves out ignored and resolved groups" do
      ingest(type, "IgnoredError" => 17, "ResolvedError" => 9, "OpenError" => 2)
      change_status("IgnoredError", "ignored")
      change_status("ResolvedError", "resolved")

      assert_lists transaction_errors(type), "OpenError"
    end

    test "five busier ignored groups don't crowd the unresolved one out of Top errors (#{type})" do
      noisy = (1..5).map { |i| "Noisy#{i}Error" }
      ingest(type, noisy.index_with(20).merge("QuietError" => 1))
      noisy.each { |name| change_status(name, "ignored") }

      assert_lists top_errors(type), "QuietError"
    end

    test "panels with only ignored and resolved groups say there are no unresolved errors (#{type})" do
      ingest(type, "IgnoredError" => 17, "ResolvedError" => 9)
      change_status("IgnoredError", "ignored")
      change_status("ResolvedError", "resolved")

      [top_errors(type), transaction_errors(type)].each do |panel|
        assert_lists panel
        assert_includes panel.text.squish, EMPTY
      end
    end
  end

  %w[ignored resolved].each do |status|
    test "a reopened group that was #{status} appears in both panels again" do
      ingest("web", "ReopenedError" => 17, "OpenError" => 2)
      change_status("ReopenedError", status)

      assert_lists top_errors("web"), "OpenError"
      assert_lists transaction_errors("web"), "OpenError"

      change_status("ReopenedError", "unresolved")

      [top_errors("web"), transaction_errors("web")].each do |panel|
        assert_lists panel, "ReopenedError", "OpenError"
        assert_not_includes panel.text, EMPTY
      end
    end
  end

  private

  # One batch from the agent: each error class raised the given number of times
  # in the +type+ transaction.
  def ingest(type, counts)
    errors = counts.map do |name, count|
      { "tx_type" => type, "tx" => TX.fetch(type), "class" => name, "message" => "#{name} happened",
        "backtrace" => ["app/models/#{name.underscore}.rb:3"], "count" => count, "last_at" => Time.now.to_f }
    end
    bucket = { "id" => SecureRandom.uuid, "ts" => Time.now.to_i / 60 * 60, "errors" => errors }
    post "/api/v1/ingest", params: { "v" => 1, "app" => @shop.name, "buckets" => [bucket] }.to_json,
                           headers: { "Content-Type" => "application/json", "Authorization" => "Bearer nf_shop" }
    assert_response :accepted
  end

  def group(error_class) = ErrorGroup.find_by!(app_id: @shop.id, error_class: error_class)

  def change_status(error_class, status)
    patch "/apps/#{@shop.to_param}/errors/#{group(error_class).fingerprint}/status", params: { to: status }
    assert_response :see_other
    assert_equal status, group(error_class).status
  end

  def top_errors(type)
    get "/apps/#{@shop.to_param}", params: { type: type }
    panel("Top errors")
  end

  def transaction_errors(type)
    get "/apps/#{@shop.to_param}/transaction", params: { type: type, name: TX.fetch(type) }
    panel("Errors")
  end

  def panel(heading)
    assert_response :success
    found = css_select("main .panel").select { |p| p.css("h2").any? { |h| h.text.squish == heading } }
    assert_equal 1, found.size, "expected one #{heading.inspect} panel on #{request.fullpath}"
    found.first
  end

  # The panel links to exactly these groups, among all the app's groups.
  def assert_lists(panel, *expected)
    listed = ErrorGroup.where(app_id: @shop.id).select do |g|
      panel.css("a[href*='/errors/#{g.fingerprint}']").any?
    end
    assert_equal expected.sort, listed.map(&:error_class).sort, "groups in the panel at #{request.fullpath}"
  end
end

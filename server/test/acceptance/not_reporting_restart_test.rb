require "test_helper"
require "open3"
require "tempfile"

# Server restarts, cron and upgrades need separate processes. Each test gets its
# own scratch database, so nothing one process remembers leaks into another test.
class NotReportingRestartTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  DIR = Rails.root.join("test/acceptance/not_reporting")

  setup do
    @database = "rubyapm_acceptance_#{Process.pid}_#{SecureRandom.hex(4)}"
    command("createdb", *pg_args, @database)
  end

  teardown { system("dropdb", "--if-exists", "--force", *pg_args, @database, out: File::NULL, err: File::NULL) }

  private

  def server_url = ENV["DATABASE_URL"] && URI(ENV["DATABASE_URL"])
  def pg_args = server_url ? [ "--maintenance-db=#{server_url}" ] : []
  def database_url = server_url ? server_url.tap { |u| u.path = "/#{@database}" }.to_s : "postgresql:///#{@database}"

  def command(*args, env: {})
    out, err, status = Open3.capture3(env, *args, chdir: Rails.root.to_s)
    assert status.success?, "#{args.first(3).join(' ')} failed:\n#{err.lines.first(15).join}#{out.last(1000)}"
    out
  end

  def rails_env(name)
    clean = ENV.keys.grep(/\A(RUBY_APM|NEW_FENIC)_/).to_h { |k| [ k, nil ] }
    clean.merge("RAILS_ENV" => name, "DATABASE_URL" => database_url, "SECRET_KEY_BASE" => "a" * 64,
                "RUBY_APM_MAINTENANCE" => "0")
  end

  def load_schema(file)
    command("psql", "-q", "-v", "ON_ERROR_STOP=1", "-d", database_url, "-f", file.to_s)
  end

  def sql(statement)
    command("psql", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-d", database_url, "-c", statement)
  end

  # Runs +code+ in a fresh Rails process, with `s` a Scenario. Returns what it
  # passed to s.result.
  def process(code)
    Tempfile.create([ "scenario", ".rb" ]) do |file|
      file.write("require #{DIR.join('scenario').to_s.inspect}\ns = Scenario.new\n#{code}")
      file.flush
      out = command(RbConfig.ruby, "bin/rails", "runner", file.path, env: rails_env("test"))
      line = out.lines.reverse.find { |l| l.start_with?("RESULT ") }
      line && JSON.parse(line.delete_prefix("RESULT "))
    end
  end

  test "after the server restarts, agents get 5 minutes to report before anything opens" do
    load_schema(Rails.root.join("db/structure.sql"))
    # A server that was running normally, then stopped an hour ago.
    process(<<~RUBY)
      back = App.create!(name: "Comes back", api_key: "nf_back")
      gone = App.create!(name: "Stays gone", api_key: "nf_gone")
      start = Time.now - 70 * 60
      8.times do |i|
        s.at(start + i * 60)
        s.report(back, :healthy)
        s.report(gone, :errors)
        s.evaluate_alerts
      end
    RUBY

    seen = process(<<~RUBY)
      back = App.find_by!(name: "Comes back")
      gone = App.find_by!(name: "Stays gone")
      errors = gone.alert_policies.find_by!(name: "Web error rate high").open_incident or raise "no error incident"
      start = Time.now
      early = []
      15.times do |i|
        s.at(start + i * 60)
        s.report(back, :idle) if i >= 3
        s.evaluate_alerts
        early.concat(s.not_reporting(back) + s.not_reporting(gone)) if i <= 4
      end
      s.result(early: early.size, back: s.not_reporting(back).size, gone: s.not_reporting(gone).map { |r| r["open"] },
               errors_open: errors.reload.open?)
    RUBY

    assert_equal 0, seen["early"], "no \"not reporting\" incident in the first 4 minutes after a restart"
    assert_equal 0, seen["back"], "an app that reports after 3 minutes never gets one"
    assert_equal [ true ], seen["gone"], "an app that stays silent gets one once the grace period is over"
    assert seen["errors_open"], "its error incident stays open across the restart"
  end

  test "a silent app is noticed when cron runs the alerts, one process per minute" do
    load_schema(Rails.root.join("db/structure.sql"))
    origin = Time.now.to_i - 20 * 60
    process(<<~RUBY)
      app = App.create!(name: "Cron Shop", api_key: "nf_cron")
      6.times do |i|
        s.at(Time.at(#{origin} + i * 60))
        s.report(app, :healthy)
        s.evaluate_alerts
      end
    RUBY

    seen = nil
    (6..16).each do |i|
      seen = process(<<~RUBY)
        s.at(Time.at(#{origin} + #{i} * 60))
        s.evaluate_alerts
        s.result(s.not_reporting(App.find_by!(name: "Cron Shop")).map { |r| r["open"] })
      RUBY
    end

    assert_equal [ true ], seen
  end

  test "apps that existed before the upgrade are covered" do
    # The schema and rows of a server from before this feature.
    load_schema(DIR.join("structure_before.sql"))
    sql(<<~SQL)
      INSERT INTO apps (name, api_key, last_seen_at, created_at, updated_at)
      VALUES ('Old Shop', 'nf_old', now() at time zone 'utc' - interval '1 hour',
              now() at time zone 'utc' - interval '30 days', now() at time zone 'utc' - interval '30 days');
      INSERT INTO alert_policies (app_id, name, metric, comparison, threshold, created_at, updated_at)
      SELECT apps.id, d.name, d.metric, d.comparison, d.threshold, apps.created_at, apps.created_at
      FROM apps, (VALUES ('Web Apdex low', 'apdex', 'below', 0.85), ('Web error rate high', 'error_rate', 'above', 5),
                         ('Web p95 slow', 'p95', 'above', 2000)) AS d(name, metric, comparison, threshold);
    SQL
    # What the server does on boot (bin/docker-entrypoint).
    command(RbConfig.ruby, "bin/rails", "db:prepare", env: rails_env("production"))

    seen = process(<<~RUBY)
      app = App.find_by!(name: "Old Shop")
      start = Time.now
      15.times do |i|
        s.at(start + i * 60)
        s.evaluate_alerts
      end
      s.result(s.not_reporting(app).map { |r| r["open"] })
    RUBY

    assert_equal [ true ], seen
  end
end

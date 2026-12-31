require "test_helper"
require "socket"
require "net/http"
require "mail"

# Acceptance support for alert emails.
#
# Everything runs the way an operator runs it: a real server and a real
# `rails rubyapm:alerts` in production mode, configured through the
# environment, against the test database, talking to a fake SMTP server.
#
# The ticket names no SMTP settings, so these tests fix the names (following
# the RUBY_APM_ prefix of the other settings):
#
#   RUBY_APM_SMTP_ADDRESS  SMTP host; unset means email is not configured
#   RUBY_APM_SMTP_PORT     SMTP port
#   RUBY_APM_SMTP_FROM     sender address
#
# The fake server offers neither STARTTLS nor AUTH and no user name is set, so
# plain unauthenticated SMTP must work.
module EmailAcceptance
  # :ok      accepts mail
  # :reject  refuses every recipient, with a reply that names internal things
  # :hang    accepts the connection and never says anything
  # :stall   takes the whole message, then never confirms it
  class FakeSmtp
    SECRET = "vault7.corp.internal"

    Message = Struct.new(:recipients, :data)

    attr_reader :port, :messages, :durations
    attr_accessor :mode

    def initialize(mode = :ok)
      @mode = mode
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      @messages = []
      @durations = [] # seconds each hung connection was held before the client gave up
      @connections = 0
      @lock = Mutex.new
      @threads = []
      @acceptor = Thread.new do
        loop do
          client = @server.accept
          @lock.synchronize { @connections += 1 }
          @threads << Thread.new(client) { |c| serve(c) }
        end
      rescue IOError
        nil
      end
    end

    def connections = @lock.synchronize { @connections }

    def close
      @acceptor.kill
      @threads.each(&:kill)
      @server.close
    end

    private

    def serve(client)
      return wait_for_hangup(client) if mode == :hang

      client.write "220 fake ESMTP\r\n"
      recipients = []
      while (line = client.gets)
        case line
        when /\A(EHLO|HELO)/i then client.write "250 fake\r\n"
        when /\AMAIL /i
          recipients = []
          client.write "250 OK\r\n"
        when /\ARCPT TO:\s*<([^>]*)>/i
          if mode == :reject
            client.write "550 5.1.1 relay denied by #{SECRET}\r\n"
          else
            recipients << $1.downcase
            client.write "250 OK\r\n"
          end
        when /\ADATA/i
          next client.write("554 no valid recipients\r\n") if recipients.empty?

          client.write "354 go ahead\r\n"
          data = +""
          while (l = client.gets) && l != ".\r\n"
            data << l.sub(/\A\./, "")
          end
          return wait_for_hangup(client) if mode == :stall

          @lock.synchronize { @messages << Message.new(recipients, data) }
          client.write "250 queued\r\n"
        when /\AQUIT/i
          client.write "221 bye\r\n"
          break
        else client.write "250 OK\r\n"
        end
      end
    rescue IOError, SystemCallError
      nil
    ensure
      client.close unless client.closed?
    end

    def wait_for_hangup(client)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        nil while client.gets
      rescue IOError, SystemCallError
        nil
      end
      @lock.synchronize { @durations << Process.clock_gettime(Process::CLOCK_MONOTONIC) - started }
    end
  end

  # Records webhook bodies and answers with +status+.
  class WebhookReceiver
    attr_reader :url, :bodies

    def initialize(status = "200 OK")
      @server = TCPServer.new("127.0.0.1", 0)
      @url = "http://127.0.0.1:#{@server.addr[1]}/hook"
      @bodies = []
      @thread = Thread.new do
        loop do
          client = @server.accept
          length = 0
          while (line = client.gets) && line != "\r\n"
            length = line.split(":", 2).last.to_i if line.downcase.start_with?("content-length:")
          end
          @bodies << JSON.parse(client.read(length))
          client.write "HTTP/1.1 #{status}\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
          client.close
        end
      rescue IOError
        nil
      end
    end

    def close
      @thread.kill
      @server.close
    end
  end

  # Just enough of a browser to use the dashboard's pages and forms.
  class Browser
    def initialize(port)
      @port = port
      @cookies = {}
      @ip = "10.#{rand(256)}.#{rand(256)}.#{rand(1..254)}" # own sign-in rate limit bucket
    end

    def get(path) = follow(Net::HTTP::Get.new(path))

    def sign_in(email, password)
      form = get("/login").css("form").find { |f| f.at_css("input[type=password]") }
      page = submit(form, set: { "email" => email, "password" => password })
      raise "sign-in failed for #{email}" if page.at_css("input[type=password][name=password]") && !page.text.include?("Signed-in browsers")
    end

    # Submits +form+ as a browser would. +set+ overrides field values;
    # +checked+ maps a checkbox node to true or false.
    def submit(form, set: {}, button: nil, checked: {})
      fields = []
      form.css("input, select, textarea").each do |el|
        name = el["name"]
        next if name.nil? || el["disabled"]

        type = el["type"].to_s.downcase
        next if %w[submit button image reset file].include?(type)

        if %w[checkbox radio].include?(type)
          on = checked.key?(el) ? checked[el] : !el["checked"].nil?
          fields << [name, el["value"] || "on"] if on
        elsif el.name == "select"
          option = el.at_css("option[selected]") || el.at_css("option")
          fields << [name, option["value"] || option.text] if option
        else
          fields << [name, el.name == "textarea" ? el.text : el["value"].to_s]
        end
      end
      set.each { |k, v| fields.reject! { |n, _| n == k }.push([k, v]) }
      button ||= form.at_css("input[type=submit], button[type=submit], button:not([type])")
      fields << [button["name"], button["value"].to_s] if button && button["name"]

      uri = URI(form["action"].to_s)
      action = [uri.path, uri.query].compact.join("?")
      request = if form["method"].to_s.downcase == "get"
        Net::HTTP::Get.new("#{action}?#{URI.encode_www_form(fields)}")
      else
        Net::HTTP::Post.new(action).tap { |r| r.set_form_data(fields) }
      end
      follow(request)
    end

    private

    def follow(request, hops = 5)
      request["Cookie"] = @cookies.map { |k, v| "#{k}=#{v}" }.join("; ")
      request["X-Forwarded-For"] = @ip
      response = Net::HTTP.start("127.0.0.1", @port, read_timeout: 30) { |http| http.request(request) }
      Array(response.get_fields("set-cookie")).each do |cookie|
        name, value = cookie.split(";", 2).first.split("=", 2)
        value.to_s.empty? ? @cookies.delete(name) : @cookies[name] = value
      end
      if response.is_a?(Net::HTTPRedirection) && hops.positive?
        location = URI(response["location"])
        return follow(Net::HTTP::Get.new([location.path, location.query].compact.join("?")), hops - 1)
      end
      raise "#{request.method} #{request.path} -> HTTP #{response.code}" unless response.code.to_i < 400 || response.code == "422"

      Nokogiri::HTML(response.body.dup.force_encoding("UTF-8"))
    end
  end

  # Base class: committed data (other processes must see it) and cleanup.
  class TestCase < ActiveSupport::TestCase
    self.use_transactional_tests = false

    BASE_URL = "https://apm.example.test/apm"
    PASSWORD = "correct horse battery staple"

    setup do
      @closables = []
      @pids = []
      @files = []
      wipe
    end

    teardown do
      @pids.each { |pid| stop(pid) }
      @closables.each(&:close)
      @files.each { |f| FileUtils.rm_f(f) }
      wipe
    end

    private

    def wipe
      [Incident, AlertPolicy, AppRollup, TxRollup, ApiToken, Session, User, App].each(&:delete_all)
    end

    def smtp(mode = :ok) = FakeSmtp.new(mode).tap { |s| @closables << s }
    def webhook(status = "200 OK") = WebhookReceiver.new(status).tap { |w| @closables << w }

    def smtp_env(port)
      { "RUBY_APM_SMTP_ADDRESS" => "127.0.0.1", "RUBY_APM_SMTP_PORT" => port.to_s,
        "RUBY_APM_SMTP_FROM" => "rubyapm@example.test" }
    end

    def free_port
      server = TCPServer.new("127.0.0.1", 0)
      server.addr[1].tap { server.close }
    end

    def child_env(extra)
      database = ActiveRecord::Base.connection_db_config.database
      url = ENV["DATABASE_URL"] ? URI(ENV["DATABASE_URL"]).tap { |u| u.path = "/#{database}" }.to_s : "postgresql:///#{database}"
      # nil removes a variable: nothing from the developer's shell leaks in.
      clean = ENV.keys.grep(/\A(RUBY_APM|NEW_FENIC|SMTP)_/).to_h { |k| [k, nil] }
      clean.merge(
        "RAILS_ENV" => "production", "DATABASE_URL" => url, "SECRET_KEY_BASE" => "a" * 64,
        "RUBY_APM_BASE_URL" => BASE_URL, "RUBY_APM_MAINTENANCE" => "0", "RUBY_APM_WEBHOOKS_ALLOW_PRIVATE" => "1",
        "RAILS_RELATIVE_URL_ROOT" => nil, "RAILS_LOG_LEVEL" => "info"
      ).merge(extra)
    end

    def spawn_rails(env, *args)
      log = Rails.root.join("tmp", "acceptance-#{Process.pid}-#{SecureRandom.hex(4)}.log").to_s
      pid = Process.spawn(child_env(env), RbConfig.ruby, "bin/rails", *args, chdir: Rails.root.to_s, out: log, err: log)
      @pids << pid
      @files << log
      [pid, log]
    end

    def stop(pid)
      Process.kill("KILL", pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    # One evaluation of every policy, as cron would run it. Returns the seconds taken.
    def evaluate_alerts(env)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      pid, log = spawn_rails(env, "rubyapm:alerts")
      status = nil
      until status
        _, status = Process.wait2(pid, Process::WNOHANG)
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        flunk "rubyapm:alerts still running after 90 s\n#{File.read(log).last(3000)}" if !status && elapsed > 90
        sleep 0.05 unless status
      end
      assert status.success?, "rubyapm:alerts failed:\n#{File.read(log).last(3000)}"
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end

    # Boots the dashboard and returns a browser signed in as +user+.
    def browse(user, env)
      port = free_port
      pidfile = Rails.root.join("tmp", "acceptance-#{port}.pid").to_s
      @files << pidfile
      pid, log = spawn_rails(env, "server", "-b", "127.0.0.1", "-p", port.to_s, "-P", pidfile)
      deadline = Time.now + 60
      begin
        Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/up")).value
      rescue StandardError
        dead = Process.wait(pid, Process::WNOHANG)
        flunk "server did not start:\n#{File.read(log).last(3000)}" if dead || Time.now > deadline
        sleep 0.2
        retry
      end
      Browser.new(port).tap { |b| b.sign_in(user.email, PASSWORD) }
    end

    def user(email, role: "member")
      User.create!(email: email, role: role, password: PASSWORD)
    end

    # An app whose only policies are the ones a test adds.
    def quiet_app(name)
      App.create!(name: name, api_key: "nf_#{SecureRandom.hex(8)}").tap { |a| a.alert_policies.destroy_all }
    end

    def error_policy(app, name, webhook_url: nil, threshold: 7.5)
      app.alert_policies.create!(name: name, metric: "error_rate", comparison: "above", threshold: threshold,
                                 window_minutes: 5, min_samples: 10, webhook_url: webhook_url)
    end

    # The same web traffic in every recent minute; error rate = errors/count.
    def traffic(app, count:, errors:)
      now = Time.at(Time.now.to_i / 60 * 60).utc
      (-3..12).each do |ago|
        AppRollup.upsert({ app_id: app.id, ts: now - ago.minutes, tx_type: "web", count: count, total: count * 100,
                           min: 100, max: 100, errors_count: errors, apdex_s: count, apdex_t: 0, apdex_f: 0, hist: [] },
                         unique_by: %i[app_id ts tx_type])
      end
    end

    def breaking(app) = traffic(app, count: 20, errors: 5)   # 25 %
    def recovered(app) = traffic(app, count: 40, errors: 1)  # 2.5 %

    def incident_url(incident)
      "#{BASE_URL}/apps/#{incident.app.to_param}/alerts?incident=#{incident.id}"
    end

    # Subject and every text part, decoded.
    def readable(message)
      mail = Mail.new(message.data)
      parts = mail.multipart? ? mail.all_parts.reject(&:multipart?) : [mail]
      bodies = parts.map do |part|
        body = part.decoded.dup.force_encoding("UTF-8")
        part.mime_type == "text/html" ? "#{body}\n#{Nokogiri::HTML(body).text}" : body
      end
      [mail.subject, *bodies].join("\n")
    end
  end
end

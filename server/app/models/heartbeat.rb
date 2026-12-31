# When the server's moving parts were last seen running, and since when without
# a break. Kept in the database because alerts may be evaluated by a new process
# every minute (cron). Silence from an app only counts while the server was
# there to hear it: after a restart every app looks silent.
#
#   "alerts"  beaten by each alert evaluation
#   "web"     beaten by the web server, which receives the payloads (config.ru)
class Heartbeat < ApplicationRecord
  # A longer pause than this between beats means it was not running.
  STALE_AFTER = 150.seconds
  WEB_INTERVAL = 30

  def self.beat(name, now = Time.current)
    row = find_or_initialize_by(name: name)
    row.since = now if row.new_record? || row.beat_at < now - STALE_AFTER
    row.update!(beat_at: now)
    row
  rescue ActiveRecord::RecordNotUnique
    retry # another process created the row first
  end

  # Since when payloads could have arrived and been noticed, given that alerts
  # have been evaluated since +alerts_since+. nil while the web server is down.
  def self.listening_since(alerts_since, now)
    web = find_by(name: "web")
    return alerts_since unless web
    return nil if web.beat_at < now - STALE_AFTER

    [alerts_since, web.since].max
  end

  def self.keep_beating_web
    Thread.new do
      Thread.current.name = "rubyapm-heartbeat"
      loop do
        begin
          Rails.application.executor.wrap { beat("web") }
        rescue StandardError => e
          Rails.logger.error("[rubyapm-heartbeat] #{e.class}: #{e.message}")
        end
        sleep WEB_INTERVAL
      end
    end
  end
end

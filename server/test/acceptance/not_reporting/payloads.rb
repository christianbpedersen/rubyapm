# Agent payloads for the "not reporting" acceptance tests, sent as JSON to the
# ingest API. Also loaded by the scripts that run in their own Rails process.
module NotReportingPayloads
  TX = "OrdersController#create"

  # :errors  web traffic with 80% errors and a very low Apdex
  # :healthy web traffic with no errors and a high Apdex
  # :sick    errors, plus many slow queries and a slow external API
  # :idle    no requests at all, only the runtime sample an idle agent sends
  def self.document(kind, at: Time.now)
    buckets = kind == :idle ? [] : [bucket(kind, (at.to_i / 60 - 1) * 60)]
    { "v" => 1, "agent" => "0.2.4", "app" => "acceptance", "env" => "production", "host" => "web-1", "pid" => 4242,
      "sent_at" => at.to_f, "buckets" => buckets, "traces" => [], "slow_queries" => [],
      "runtime" => { "elapsed_ms" => 60_000.0, "cpu_ms" => 100.0, "rss_mb" => 120.0, "threads" => 5 } }
  end

  def self.bucket(kind, ts)
    bad = kind != :healthy
    duration = bad ? 3000.0 : 100.0
    hist_index = (Math.log(duration) / Math.log(1.25)).ceil
    transaction = { "type" => "web", "name" => TX, "count" => 20, "total" => duration * 20, "min" => duration,
                    "max" => duration, "errors" => bad ? 16 : 0, "apdex" => bad ? [0, 0, 20] : [20, 0, 0],
                    "hist" => { hist_index.to_s => 20 } }
    sql = []
    if kind == :sick
      transaction["segments"] = [{ "name" => "External/api.stripe.com/GET", "cat" => "external", "count" => 20,
                                   "txns" => 20, "total" => 40_000.0, "excl" => 40_000.0, "min" => 2000.0, "max" => 2000.0 }]
      sql = [{ "key" => "slowkey", "sql" => "SELECT * FROM orders", "tx_type" => "web", "tx" => TX, "count" => 100,
               "txns" => 20, "total" => 50_000.0, "min" => 500.0, "max" => 500.0, "slow" => 100 }]
    end
    { "id" => SecureRandom.uuid, "ts" => ts, "transactions" => [transaction], "sql" => sql, "errors" => [], "events" => [] }
  end
end

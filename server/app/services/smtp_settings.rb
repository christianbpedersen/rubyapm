# Outgoing mail, configured through the environment. Without
# RUBY_APM_SMTP_ADDRESS the server sends no email.
module SmtpSettings
  # Per network operation; Notifier also caps the whole send.
  OPEN_TIMEOUT = 5
  READ_TIMEOUT = 8

  def self.configured?
    ENV["RUBY_APM_SMTP_ADDRESS"].present?
  end

  def self.from
    ENV["RUBY_APM_SMTP_FROM"].presence || "rubyapm@#{host}"
  end

  # RUBY_APM_SMTP_TLS: "tls" (TLS from the first byte), "starttls" (required),
  # "auto" (STARTTLS if offered) or "none". By default port 465 means "tls",
  # and a user name means "starttls" so the password never goes out in clear.
  def self.to_h
    port = Integer(ENV["RUBY_APM_SMTP_PORT"].presence || 587)
    user = ENV["RUBY_APM_SMTP_USERNAME"].presence
    mode = ENV["RUBY_APM_SMTP_TLS"].presence || (port == 465 ? "tls" : user ? "starttls" : "auto")
    raise ArgumentError, "RUBY_APM_SMTP_TLS must be tls, starttls, auto or none" unless %w[tls starttls auto none].include?(mode)

    {
      address: ENV["RUBY_APM_SMTP_ADDRESS"], port: port, domain: host,
      user_name: user, password: (ENV["RUBY_APM_SMTP_PASSWORD"] if user), authentication: (:plain if user),
      tls: mode == "tls", enable_starttls: (:always if mode == "starttls"), enable_starttls_auto: mode == "auto",
      open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT
    }
  end

  def self.host
    URI(Notifier.base_url).host
  end
end

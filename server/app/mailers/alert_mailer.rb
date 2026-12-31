class AlertMailer < ActionMailer::Base
  # +data+ is Notifier#payload, so the email says what the webhook says.
  def incident(recipient, data)
    @text = data[:text]
    @account_url = "#{Notifier.base_url.chomp('/')}/account"
    state = data[:event] == "opened" ? "Opened" : "Resolved"
    mail(to: recipient, from: SmtpSettings.from, subject: "[RubyAPM] #{state}: #{data[:app]} · #{data[:policy]}",
         delivery_method_options: SmtpSettings.to_h)
  end
end

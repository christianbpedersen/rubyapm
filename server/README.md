# RubyAPM server

The ingest API and dashboard. Setup, features and deployment are described in
the [repository README](../README.md).

## Testing a webhook

A saved alert policy with a webhook has a *Send test* button on its edit page.
It posts one message to the saved URL, with `"event": "test"` and a `text`
naming the app and policy, and shows whether it was delivered. The same address
rules apply as for real notifications. No incident is created, and email is not
tested.

## Alert emails (SMTP)

When SMTP is configured, every user is emailed when an alert incident opens and
when it resolves, whether or not the policy also has a webhook. Each user can
turn this off under *Account*. Without SMTP nothing is sent, and only policies
with a webhook notify anyone.

Set these in the server's environment (and in the environment of
`bin/rails rubyapm:alerts`, if you run evaluation from cron), then restart:

| Variable | Default | |
|---|---|---|
| `RUBY_APM_SMTP_ADDRESS` | unset | SMTP host. Unset means email is off. |
| `RUBY_APM_SMTP_PORT` | `587` | SMTP port. |
| `RUBY_APM_SMTP_FROM` | `rubyapm@<host of RUBY_APM_BASE_URL>` | Sender address. Most providers require one they have verified. |
| `RUBY_APM_SMTP_USERNAME` | unset | Set to authenticate (AUTH PLAIN). |
| `RUBY_APM_SMTP_PASSWORD` | unset | Password or API key for that user. |
| `RUBY_APM_SMTP_TLS` | see below | `starttls` (required), `tls` (TLS from the first byte), `auto` (STARTTLS if the server offers it) or `none`. |

The default for `RUBY_APM_SMTP_TLS` is `tls` on port 465, otherwise `starttls`
when a user name is set (so the password is never sent in clear), otherwise
`auto`. Certificates are verified; for a local relay with a self-signed
certificate use `none`.

Links in the emails start with `RUBY_APM_BASE_URL`, so set it to the address
people use to reach the dashboard.

```bash
RUBY_APM_BASE_URL=https://apm.example.com
RUBY_APM_SMTP_ADDRESS=smtp.example.com
RUBY_APM_SMTP_FROM=rubyapm@example.com
RUBY_APM_SMTP_USERNAME=apikey
RUBY_APM_SMTP_PASSWORD=...
```

### When sending fails

Emails are sent during alert evaluation, one per user, and each send gives up
after 10 seconds. A failure shows as "email delivery failed" in the incident's
*Notification* column; the SMTP error itself is only in the server log (search
for `[alert email]`). If the server is unreachable, hangs or rejects the login,
the remaining users are not tried for that event; if it refuses one message,
the others are still sent. Failed emails are not retried.

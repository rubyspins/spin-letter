# spin-letter

A tiny, self-hosted newsletter server for the Ruby Spins blog — built with `spin-road`,
`spin-off`, and its own SMTP + RFC 6376 DKIM mailer. Runs on CRuby and compiles to a single
native binary with Spinel.

## Features

- **Relay or direct:** `MAIL_MODE=smtp` sends through a relay and checks its certificate before
  the password goes out. `MAIL_MODE=direct` delivers to recipient MX servers over port 25 with
  RSA-SHA256 DKIM signing. `MAIL_MODE=file` writes `.eml` files.
- **Daily limit:** `MAIL_DAILY_LIMIT` stops at a relay's daily quota. Confirmations go first, and
  posts leave a fifth of the limit free for them.
- **Bilingual EN & JA:** double opt-in confirmation, RFC 8058 one-click unsubscribe, and
  automatic Atom feed polling for `/blog/feed.xml` and `/ja/blog/feed.xml`.
- **Durable SQLite outbox:** transactional with subscribe/broadcast, exponential backoff
  on temporary `4xx` responses, permanent fail on `5xx`. A relay that is down or refuses the
  login leaves the queue as it is.
- **Abuse protection:** per-IP rate limiting + hidden `website` honeypot + privacy-safe
  responses (never reveals whether an address is already subscribed).

## Local quick start

```sh
bundle install
bundle exec ruby test/spin_letter_test.rb
bundle exec ruby server.rb migrate
bundle exec ruby server.rb serve
```

## Deploying

For a host with Podman Quadlet and the shared edge nginx: a web server and a mail worker, 64 MB at most each.

1. Put `SSH_HOST`, `PUBLIC_HOST`, `EDGE_CERT` and `EDGE_KEY` in `.env.deploy-staging` and
   `.env.deploy-production` (Git ignores both), and copy `.env.example` to
   `/root/app/spin-letter/spin-letter.env` on the host, mode 600.
2. Release, staging first. It backs up the database, migrates it and checks `/health`:
   ```sh
   deploy/deploy.sh staging
   deploy/deploy.sh staging --rollback   # back to the release before
   ```
3. On the host, once: mark today's posts as sent, so that only new ones are mailed.
   ```sh
   podman exec spin-letter spin-letter sync-feed --seed
   ```

`.env.example` sends through Resend: add its DNS records to the domain, and put an API key with sending
access only in `SMTP_PASS`. To send directly instead, set `MAIL_MODE=direct` and `DKIM_KEY_PATH=/data/dkim.pem`,
run `spin-letter dkim-keygen /data`, add the records it prints and restart the worker. The host must be
allowed to send on port 25.

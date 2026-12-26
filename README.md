# spin-letter

A tiny, self-hosted newsletter server for the Ruby Spins blog — built with `spin-road`,
`spin-off`, and its own zero-third-party SMTP + RFC 6376 DKIM mailer. Runs on CRuby and
compiles to a single native binary with Spinel.

## Features

- **Zero third-party services:** delivers directly to recipient MX servers over port 25
  with opportunistic `STARTTLS` and RSA-SHA256 DKIM signing (optional SMTP relay fallback
  via `MAIL_MODE=smtp`, or `.eml` files via `MAIL_MODE=file` in dev/tests).
- **Bilingual EN & JA:** double opt-in confirmation, RFC 8058 one-click unsubscribe, and
  automatic Atom feed polling for `/blog/feed.xml` and `/ja/blog/feed.xml`.
- **Durable SQLite outbox:** transactional with subscribe/broadcast, exponential backoff
  on temporary `4xx` responses, permanent fail on `5xx`.
- **Abuse protection:** per-IP rate limiting + hidden `website` honeypot + privacy-safe
  responses (never reveals whether an address is already subscribed).

## Local quick start

```sh
bundle install
bundle exec ruby test/spin_letter_test.rb
bundle exec ruby server.rb migrate
bundle exec ruby server.rb dkim-keygen data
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
3. On the host, once: make the DKIM key, and mark today's posts as sent, so that only new ones are mailed.
   ```sh
   letter() { podman exec spin-letter spin-letter "$@"; }
   letter dkim-keygen /data
   letter sync-feed --seed
   systemctl restart spin-letter-worker   # reads the new key
   ```
4. Add the DNS records it prints, with `mail` as a plain A record that Cloudflare doesn't proxy, set the
   address's reverse DNS to that name, and check that the host may send on port 25. Vultr opens it on
   request; without it, use a relay with `MAIL_MODE=smtp`.

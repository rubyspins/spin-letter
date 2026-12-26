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

## Deploying to Vultr (Podman Quadlet)

1. Generate the DKIM key on the host and add the printed DNS records in Cloudflare
   (DKIM TXT, SPF TXT, DMARC TXT, `mail.rubyspins.org` A record grey-cloud, plus PTR
   in Vultr's IPv4 Reverse DNS settings, and ensure Vultr has outbound port 25 unblocked):
   ```sh
   podman run --rm -v /root/app/spin-letter/data:/data:Z localhost/spin-letter:current spin-letter dkim-keygen /data
   ```
2. Copy `.env.example` to `/root/app/spin-letter/spin-letter.env`, install `deploy/nginx.conf`,
   and deploy:
   ```sh
   SSH_HOST=70.34.246.207 deploy/deploy.sh   # staging first
   ```
3. Seed existing blog posts so only future posts are emailed:
   ```sh
   podman run --rm --env-file /root/app/spin-letter/spin-letter.env -v /root/app/spin-letter/data:/data:Z localhost/spin-letter:current spin-letter sync-feed --seed
   ```

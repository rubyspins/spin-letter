# frozen_string_literal: true

# Runtime configuration read from environment variables, with sensible defaults for local dev.
module SpinLetter
  module Config
    module_function

    def env = ENV.fetch("APP_ENV", "development")
    def production? = env == "production"
    def db_path = ENV.fetch("DATABASE_PATH", "data/spin-letter.sqlite3")
    def public_url = ENV.fetch("PUBLIC_URL", "http://127.0.0.1:4108").chomp("/")
    def site_url = ENV.fetch("SITE_URL", "https://rubyspins.org").chomp("/")
    def cors_origins = ENV.fetch("CORS_ORIGINS", "https://rubyspins.org,http://127.0.0.1:5173").split(",").map(&:strip)

    # Mail delivery: "file" (dev/tests), "smtp" (relay), or "direct" (own MX + STARTTLS + DKIM).
    def mail_mode = ENV.fetch("MAIL_MODE", production? ? "direct" : "file")
    def mail_dir = ENV.fetch("MAIL_DIR", "mail")
    def mail_from_email = ENV.fetch("MAIL_FROM_EMAIL", "blog@rubyspins.org")
    def mail_from_name = ENV.fetch("MAIL_FROM_NAME", "Ruby Spins")
    def mail_helo = ENV.fetch("MAIL_HELO", "mail.rubyspins.org")

    # DKIM (RFC 6376): RSA-SHA256 private key PEM path, domain, and selector.
    def dkim_domain = ENV.fetch("DKIM_DOMAIN", "rubyspins.org")
    def dkim_selector = ENV.fetch("DKIM_SELECTOR", "s1")
    def dkim_key_path = ENV.fetch("DKIM_KEY_PATH", "")

    # Most emails to send per UTC day, 0 for no limit. Confirmations go before posts.
    def mail_daily_limit = ENV.fetch("MAIL_DAILY_LIMIT", "0").to_i

    # SMTP relay (when MAIL_MODE=smtp).
    def smtp_host = ENV.fetch("SMTP_HOST", "")
    def smtp_port = ENV.fetch("SMTP_PORT", "587").to_i
    def smtp_user = ENV.fetch("SMTP_USER", "")
    def smtp_pass = ENV.fetch("SMTP_PASS", "")

    # Atom feeds to watch (EN and JA).
    def feed_en_url = ENV.fetch("FEED_EN_URL", "#{site_url}/blog/feed.xml")
    def feed_ja_url = ENV.fetch("FEED_JA_URL", "#{site_url}/ja/blog/feed.xml")
    def feed_poll_seconds = ENV.fetch("FEED_POLL_SECONDS", "300").to_i

    # Per-IP subscribe rate limit (requests per window).
    def rate_limit_max = ENV.fetch("RATE_LIMIT_MAX", "8").to_i
    def rate_limit_window = ENV.fetch("RATE_LIMIT_WINDOW", "600").to_i
  end
end

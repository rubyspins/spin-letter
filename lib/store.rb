# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "spinoff"
require_relative "config"
require_relative "../db/migrations"

module SpinLetter
  # SQLite store over Spinoff datasets (no raw SQL queries).
  class Store
    EMAIL_RE = /\A[^\s@]+@[^\s@]+\.[^\s@]{2,}\z/
    LOCALES = %w[en ja].freeze
    MAX_ATTEMPTS = 6
    BACKOFF_SECONDS = [30, 120, 600, 1800, 7200, 21_600].freeze

    # Outbox priorities: a confirmation goes before posts that are waiting.
    CONFIRMATION = 0
    POST = 1

    attr_reader :db, :path

    def self.open(path = Config.db_path)
      dir = File.dirname(path)
      FileUtils.mkdir_p(dir) unless path == ":memory:" || dir.empty? || dir == "."
      db = Spinoff.sqlite(path, journal_mode: "WAL", busy_timeout: 5000, foreign_keys: true)
      new(db, path)
    end

    def initialize(db, path = ":memory:")
      @db = db
      @path = path
    end

    def migrate(backup: nil)
      Spinoff::Migrator.run(@db, MIGRATIONS, backup: backup)
    end

    def close = @db.close

    def subscribers = @db[:subscribers]
    def posts = @db[:posts]
    def outbox = @db[:outbox]

    def self.valid_email?(email)
      return false unless email.is_a?(String)
      clean = email.strip.downcase
      clean.length <= 254 && clean.match?(EMAIL_RE) && SpinMail::Address::PLAIN.match?(clean)
    end

    def self.normalize_locale(locale)
      l = locale.to_s.strip.downcase
      LOCALES.include?(l) ? l : "en"
    end

    # Registers or re-subscribes an address and enqueues a confirmation email atomically.
    # Returns :invalid, :already_active, or :confirmation_queued.
    def subscribe(raw_email, locale: "en")
      return :invalid unless Store.valid_email?(raw_email)
      email = raw_email.strip.downcase
      loc = Store.normalize_locale(locale)
      now = Spinoff.timestamp(Time.now.utc)
      result = :confirmation_queued

      @db.transaction(immediate: true) do
        existing = subscribers.where(email: email).first
        if existing && existing["status"] == "active" && existing["locale"] == loc
          result = :already_active
        else
          confirm_token = SecureRandom.hex(24)
          unsub_token = existing ? existing["unsub_token"] : SecureRandom.hex(24)
          if existing
            subscribers.where(id: existing["id"]).update(
              locale: loc,
              status: existing["status"] == "active" ? "active" : "pending",
              confirm_token: confirm_token,
              unsubscribed_at: nil,
              updated_at: now
            )
            if existing["status"] == "active"
              result = :already_active
            else
              enqueue_confirmation(email, loc, confirm_token, unsub_token, now)
            end
          else
            subscribers.insert(
              email: email,
              locale: loc,
              status: "pending",
              confirm_token: confirm_token,
              unsub_token: unsub_token,
              created_at: now,
              updated_at: now
            )
            enqueue_confirmation(email, loc, confirm_token, unsub_token, now)
          end
        end
      end
      result
    end

    # Confirms a pending subscriber by token. Returns the subscriber row or nil.
    def confirm(token)
      return nil if token.nil? || token.empty?
      now = Spinoff.timestamp(Time.now.utc)
      row = nil
      @db.transaction(immediate: true) do
        row = subscribers.where(confirm_token: token).first
        next if row.nil?
        unless row["status"] == "active"
          subscribers.where(id: row["id"]).update(
            status: "active",
            confirmed_at: now,
            unsubscribed_at: nil,
            updated_at: now
          )
          row = subscribers.where(id: row["id"]).first
        end
      end
      row
    end

    # Unsubscribes by token. Returns the subscriber row or nil.
    def unsubscribe(token)
      return nil if token.nil? || token.empty?
      now = Spinoff.timestamp(Time.now.utc)
      row = nil
      @db.transaction(immediate: true) do
        row = subscribers.where(unsub_token: token).first
        next if row.nil?
        unless row["status"] == "unsubscribed"
          subscribers.where(id: row["id"]).update(
            status: "unsubscribed",
            unsubscribed_at: now,
            updated_at: now
          )
          row = subscribers.where(id: row["id"]).first
        end
      end
      row
    end

    # Records a feed entry; unless seed_only is true, enqueues an email for every active
    # subscriber of that locale. Returns number of queued emails (or 0 if already seen/seeded).
    def record_post(locale:, guid:, title:, url:, summary:, published_at:, seed_only: false)
      loc = Store.normalize_locale(locale)
      now = Spinoff.timestamp(Time.now.utc)
      queued = 0
      @db.transaction(immediate: true) do
        next if posts.where(locale: loc, guid: guid).any?
        posts.insert(
          locale: loc,
          guid: guid,
          title: title,
          url: url,
          summary: summary.to_s,
          published_at: published_at.to_s,
          sent_at: seed_only ? now : nil,
          created_at: now
        )
        next if seed_only

        active = subscribers.where(locale: loc, status: "active").order(:id).all
        active.each do |sub|
          enqueue_post(sub["email"], loc, sub["unsub_token"], title, url, summary.to_s, now)
          queued += 1
        end
        posts.where(locale: loc, guid: guid).update(sent_at: now)
      end
      queued
    end

    # Claims the next due outbox row for delivery, or nil.
    def next_due_mail(now_epoch = Time.now.to_i, max_priority: POST)
      outbox.where(status: "pending")
            .where(Spinoff[:next_attempt_at] <= now_epoch)
            .where(Spinoff[:priority] <= max_priority)
            .order(:priority, :id)
            .first
    end

    # How many emails went out since a UTC date, such as "2026-12-27".
    def sent_since(date)
      outbox.where(status: "sent").where(Spinoff[:sent_at] >= date).count
    end

    def mark_sent(id)
      outbox.where(id: id).update(
        status: "sent",
        sent_at: Spinoff.timestamp(Time.now.utc),
        last_error: nil
      )
    end

    def mark_retry_or_fail(id, error_message, permanent: false, now_epoch: Time.now.to_i)
      row = outbox.where(id: id).first
      return if row.nil?
      attempts = row["attempts"].to_i + 1
      if permanent || attempts >= MAX_ATTEMPTS
        outbox.where(id: id).update(
          status: "failed",
          attempts: attempts,
          last_error: error_message.to_s[0, 500]
        )
      else
        delay = BACKOFF_SECONDS[[attempts - 1, BACKOFF_SECONDS.length - 1].min]
        outbox.where(id: id).update(
          attempts: attempts,
          next_attempt_at: now_epoch + delay,
          last_error: error_message.to_s[0, 500]
        )
      end
    end

    def stats
      {
        subscribers_active_en: subscribers.where(locale: "en", status: "active").count,
        subscribers_active_ja: subscribers.where(locale: "ja", status: "active").count,
        subscribers_pending: subscribers.where(status: "pending").count,
        subscribers_unsubscribed: subscribers.where(status: "unsubscribed").count,
        posts_recorded: posts.count,
        outbox_pending: outbox.where(status: "pending").count,
        outbox_sent: outbox.where(status: "sent").count,
        outbox_failed: outbox.where(status: "failed").count
      }
    end

    private

    def enqueue_confirmation(email, locale, confirm_token, unsub_token, now)
      confirm_url = "#{Config.public_url}/confirm/#{confirm_token}"
      unsub_url = "#{Config.public_url}/unsubscribe/#{unsub_token}"
      if locale == "ja"
        subject = "Ruby Spins ブログの購読確認"
        text = "Ruby Spins ブログのメール購読を申し込んでいただきありがとうございます。\n\n" \
               "下のリンクを開いて購読を確定してください:\n#{confirm_url}\n\n" \
               "心当たりがない場合は、このメールをそのまま破棄してください。\n"
        html = "<p>Ruby Spins ブログのメール購読を申し込んでいただきありがとうございます。</p>" \
               "<p><a href=\"#{escape_html(confirm_url)}\">購読を確定する</a></p>" \
               "<p style=\"color:#666;font-size:13px\">心当たりがない場合は、このメールをそのまま破棄してください。</p>"
      else
        subject = "Confirm your Ruby Spins blog subscription"
        text = "Thanks for subscribing to the Ruby Spins blog.\n\n" \
               "Open this link to confirm your address:\n#{confirm_url}\n\n" \
               "If you didn't ask for this, you can safely ignore this email.\n"
        html = "<p>Thanks for subscribing to the Ruby Spins blog.</p>" \
               "<p><a href=\"#{escape_html(confirm_url)}\">Confirm subscription</a></p>" \
               "<p style=\"color:#666;font-size:13px\">If you didn't ask for this, you can safely ignore this email.</p>"
      end
      outbox.insert(
        to_email: email,
        subject: subject,
        text_body: text,
        html_body: html,
        list_unsubscribe: "<#{unsub_url}>",
        priority: CONFIRMATION,
        status: "pending",
        attempts: 0,
        next_attempt_at: 0,
        created_at: now
      )
    end

    def enqueue_post(email, locale, unsub_token, title, url, summary, now)
      unsub_url = "#{Config.public_url}/unsubscribe/#{unsub_token}"
      if locale == "ja"
        subject = "Ruby Spins: #{title}"
        text = "#{title}\n\n#{summary}\n\n記事を読む:\n#{url}\n\n---\n購読を解除する: #{unsub_url}\n"
        html = "<h2><a href=\"#{escape_html(url)}\">#{escape_html(title)}</a></h2>" \
               "<p>#{escape_html(summary)}</p>" \
               "<p><a href=\"#{escape_html(url)}\">記事を読む →</a></p>" \
               "<hr><p style=\"color:#666;font-size:12px\"><a href=\"#{escape_html(unsub_url)}\">購読を解除する</a></p>"
      else
        subject = "Ruby Spins: #{title}"
        text = "#{title}\n\n#{summary}\n\nRead the post:\n#{url}\n\n---\nUnsubscribe: #{unsub_url}\n"
        html = "<h2><a href=\"#{escape_html(url)}\">#{escape_html(title)}</a></h2>" \
               "<p>#{escape_html(summary)}</p>" \
               "<p><a href=\"#{escape_html(url)}\">Read the post →</a></p>" \
               "<hr><p style=\"color:#666;font-size:12px\"><a href=\"#{escape_html(unsub_url)}\">Unsubscribe</a></p>"
      end
      outbox.insert(
        to_email: email,
        subject: subject,
        text_body: text,
        html_body: html,
        list_unsubscribe: "<#{unsub_url}>",
        priority: POST,
        status: "pending",
        attempts: 0,
        next_attempt_at: 0,
        created_at: now
      )
    end

    def escape_html(str)
      str.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub("\"", "&quot;")
    end
  end
end

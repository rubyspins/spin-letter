# frozen_string_literal: true

Encoding.default_external = Encoding::UTF_8 if RUBY_ENGINE != "spinel"

require "json"
require "road"
require "road/cors"
require_relative "lib/config"
require_relative "lib/store"
require_relative "lib/mailer"
require_relative "lib/feed"

module SpinLetter
  # Lightweight in-process per-IP rate limiter for POST /subscribe.
  class RateLimiter
    def initialize(max: Config.rate_limit_max, window: Config.rate_limit_window)
      @max = max
      @window = window
      @hits = {}
    end

    def allow?(key, now = Time.now.to_i)
      list = (@hits[key] ||= [])
      cutoff = now - @window
      list.reject! { |ts| ts <= cutoff }
      return false if list.length >= @max
      list << now
      prune(cutoff) if @hits.size > 4096
      true
    end

    def reset! = @hits.clear

    private

    def prune(cutoff)
      @hits.delete_if { |_k, v| v.empty? || v.last <= cutoff }
    end
  end

  module Pages
    module_function

    def render(locale:, title:, heading:, body:, link_label:, link_href:)
      lang = locale == "ja" ? "ja" : "en"
      <<~HTML
        <!DOCTYPE html>
        <html lang="#{lang}">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width,initial-scale=1">
          <meta name="robots" content="noindex">
          <title>#{esc(title)} — Ruby Spins</title>
          <style>
            :root { color-scheme: light dark; }
            body { font-family: system-ui, -apple-system, sans-serif; max-width: 34rem; margin: 4rem auto; padding: 0 1.25rem; line-height: 1.6; }
            h1 { font-size: 1.5rem; margin: 0 0 0.75rem; }
            a { color: #c81e3a; text-decoration: none; font-weight: 500; }
            a:hover { text-decoration: underline; }
            .back { margin-top: 1.5rem; }
          </style>
        </head>
        <body>
          <h1>#{esc(heading)}</h1>
          <p>#{esc(body)}</p>
          <p class="back"><a href="#{esc(link_href)}">#{esc(link_label)}</a></p>
        </body>
        </html>
      HTML
    end

    def blog_url(locale)
      locale == "ja" ? "#{Config.site_url}/ja/blog/" : "#{Config.site_url}/blog/"
    end

    def esc(str)
      str.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub("\"", "&quot;")
    end
  end
end

class SpinLetterApp < Road
  cors origins: SpinLetter::Config.cors_origins,
       methods: %w[GET POST OPTIONS],
       headers: %w[Content-Type Accept]

  class << self
    def store
      @store ||= SpinLetter::Store.open(SpinLetter::Config.db_path)
    end

    def store=(s)
      @store = s
    end

    def limiter
      @limiter ||= SpinLetter::RateLimiter.new
    end

    def json_request?(request)
      ct = request.header("content-type").to_s
      accept = request.header("accept").to_s
      ct.include?("application/json") || accept.include?("application/json")
    end

    def parse_subscribe_payload(request)
      ct = request.header("content-type").to_s
      if ct.include?("application/json")
        raw = request.body.to_s
        return {} if raw.empty?
        parsed = JSON.parse(raw)
        parsed.is_a?(Hash) ? parsed : {}
      else
        form = request.form
        form.is_a?(Hash) ? form : {}
      end
    rescue JSON::ParserError
      {}
    end

    def unsubscribe_result(token)
      sub = store.unsubscribe(token)
      if sub.nil?
        [404, SpinLetter::Pages.render(
          locale: "en",
          title: "Link not found",
          heading: "Unsubscribe link not found",
          body: "This unsubscribe link is invalid.",
          link_label: "Back to Ruby Spins",
          link_href: SpinLetter::Config.site_url
        )]
      elsif sub["locale"] == "ja"
        [200, SpinLetter::Pages.render(
          locale: "ja",
          title: "購読を解除しました",
          heading: "購読を解除しました",
          body: "今後のメール配信を停止しました。",
          link_label: "ブログに戻る",
          link_href: SpinLetter::Pages.blog_url("ja")
        )]
      else
        [200, SpinLetter::Pages.render(
          locale: "en",
          title: "Unsubscribed",
          heading: "You have been unsubscribed",
          body: "You will not receive any more emails from the Ruby Spins blog.",
          link_label: "Back to the blog",
          link_href: SpinLetter::Pages.blog_url("en")
        )]
      end
    end
  end

  get "/health" do
    text "ok"
  end

  post "/subscribe" do
    ip = req.header("cf-connecting-ip") || req.header("x-forwarded-for")&.split(",")&.first&.strip || "unknown"
    wants_json = SpinLetterApp.json_request?(req)

    unless SpinLetterApp.limiter.allow?(ip)
      res.status = 429
      if wants_json
        json({ ok: false, error: "rate_limited" })
      else
        html SpinLetter::Pages.render(
          locale: "en",
          title: "Too many requests",
          heading: "Slow down a bit",
          body: "Too many subscription attempts from this address. Please try again in a few minutes.",
          link_label: "Back to Ruby Spins",
          link_href: SpinLetter::Config.site_url
        )
      end
      next
    end

    payload = SpinLetterApp.parse_subscribe_payload(req)
    locale = SpinLetter::Store.normalize_locale(payload["locale"])
    honeypot = payload["website"].to_s.strip
    email = payload["email"].to_s.strip

    # Bots filling the hidden honeypot get a quiet 200 without touching the database.
    outcome = honeypot.empty? ? SpinLetterApp.store.subscribe(email, locale: locale) : :confirmation_queued

    if outcome == :invalid
      res.status = 422
      if wants_json
        json({ ok: false, error: "invalid_email" })
      elsif locale == "ja"
        html SpinLetter::Pages.render(
          locale: "ja",
          title: "メールアドレスエラー",
          heading: "メールアドレスを確認してください",
          body: "入力されたメールアドレスの形式が正しくないようです。",
          link_label: "ブログに戻る",
          link_href: SpinLetter::Pages.blog_url("ja")
        )
      else
        html SpinLetter::Pages.render(
          locale: "en",
          title: "Invalid email",
          heading: "Check your email address",
          body: "That does not look like a valid email address.",
          link_label: "Back to the blog",
          link_href: SpinLetter::Pages.blog_url("en")
        )
      end
      next
    end

    # Never reveal whether an email was already active.
    if wants_json
      json({ ok: true, status: "check_inbox", locale: locale })
    elsif locale == "ja"
      html SpinLetter::Pages.render(
        locale: "ja",
        title: "確認メールを送信しました",
        heading: "受信トレイを確認してください",
        body: "確認リンク付きのメールをお送りしました。リンクを開くと購読が確定します。",
        link_label: "ブログに戻る",
        link_href: SpinLetter::Pages.blog_url("ja")
      )
    else
      html SpinLetter::Pages.render(
        locale: "en",
        title: "Check your inbox",
        heading: "Check your inbox",
        body: "We sent a confirmation link to your email address. Open it to finish subscribing.",
        link_label: "Back to the blog",
        link_href: SpinLetter::Pages.blog_url("en")
      )
    end
  end

  get "/confirm/:token" do |token|
    sub = SpinLetterApp.store.confirm(token)
    if sub.nil?
      res.status = 404
      html SpinLetter::Pages.render(
        locale: "en",
        title: "Link not found",
        heading: "Confirmation link not found",
        body: "This confirmation link is invalid or has already been replaced.",
        link_label: "Back to Ruby Spins",
        link_href: SpinLetter::Config.site_url
      )
    elsif sub["locale"] == "ja"
      html SpinLetter::Pages.render(
        locale: "ja",
        title: "購読が確定しました",
        heading: "購読が確定しました",
        body: "新しい記事が公開されたときにメールでお届けします。",
        link_label: "ブログを読む",
        link_href: SpinLetter::Pages.blog_url("ja")
      )
    else
      html SpinLetter::Pages.render(
        locale: "en",
        title: "Subscribed",
        heading: "You are subscribed",
        body: "New Ruby Spins blog posts will arrive in your inbox as they are published.",
        link_label: "Read the blog",
        link_href: SpinLetter::Pages.blog_url("en")
      )
    end
  end

  get "/unsubscribe/:token" do |token|
    code, page = SpinLetterApp.unsubscribe_result(token)
    res.status = code
    html page
  end

  post "/unsubscribe/:token" do |token|
    code, page = SpinLetterApp.unsubscribe_result(token)
    res.status = code
    html page
  end
end

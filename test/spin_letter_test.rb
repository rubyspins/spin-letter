require "minitest/autorun"
require "socket"
require "tmpdir"
require "road/testing"
require_relative "../app"

class SpinLetterTest < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("spin-letter-test-")
    @store = SpinLetter::Store.open(File.join(@tmp, "test.sqlite3"))
    @store.migrate
    SpinLetterApp.store = @store
    SpinLetterApp.rate_limiter.clear
    @client = Road::Testing::Client.new(SpinLetterApp)
  end

  def teardown
    @store.close
    FileUtils.rm_rf(@tmp)
  end

  def test_health
    res = @client.get("/health")
    assert_equal 200, res.status
    assert_equal "ok", res.body
  end

  def test_full_subscribe_confirm_broadcast_and_unsubscribe_flow_en_and_ja
    # Subscribe EN via JSON
    res = @client.request(
      "POST",
      "/subscribe",
      headers: { "Content-Type" => "application/json", "Accept" => "application/json" },
      body: JSON.generate({ email: "Alice@Example.com", locale: "en" })
    )
    assert_equal 200, res.status
    assert_equal({ "ok" => true, "status" => "check_inbox", "locale" => "en" }, JSON.parse(res.body))

    # Subscribe JA via HTML form
    res_ja = @client.request(
      "POST",
      "/subscribe",
      headers: { "Content-Type" => "application/x-www-form-urlencoded" },
      body: "email=taro%40example.jp&locale=ja"
    )
    assert_equal 200, res_ja.status
    assert_includes res_ja.body.dup.force_encoding(Encoding::UTF_8), "受信トレイを確認してください"

    # Both confirmation emails are queued in outbox
    assert_equal 2, @store.outbox.where(status: "pending").count

    # Deliver confirmation emails to file sink
    mailer = SpinLetter::Mailer.new(delivery: SpinMail::FileDelivery.new(File.join(@tmp, "mail")))
    assert_equal 2, mailer.deliver_pending(@store)
    assert_equal 2, Dir.glob(File.join(@tmp, "mail", "*.eml")).length
    assert_equal 2, @store.outbox.where(status: "sent").count

    # Confirm both subscribers
    en_sub = @store.subscribers.where(email: "alice@example.com").first
    ja_sub = @store.subscribers.where(email: "taro@example.jp").first
    assert_equal "pending", en_sub["status"]

    c_en = @client.get("/confirm/#{en_sub["confirm_token"]}")
    assert_equal 200, c_en.status
    assert_includes c_en.body, "You are subscribed"

    c_ja = @client.get("/confirm/#{ja_sub["confirm_token"]}")
    assert_equal 200, c_ja.status
    assert_includes c_ja.body.dup.force_encoding(Encoding::UTF_8), "購読が確定しました"

    # Re-subscribing an active address does not leak status or enqueue duplicate confirmation
    res_again = @client.request(
      "POST",
      "/subscribe",
      headers: { "Content-Type" => "application/json" },
      body: JSON.generate({ email: "alice@example.com", locale: "en" })
    )
    assert_equal 200, res_again.status
    assert_equal 0, @store.outbox.where(status: "pending").count

    # Seed an old post (must NOT queue email), then record a new EN post (queues 1 email for Alice only)
    assert_equal 0, @store.record_post(
      locale: "en", guid: "https://rubyspins.org/blog/old/", title: "Old",
      url: "https://rubyspins.org/blog/old/", summary: "old", published_at: "2026-12-25T00:00:00Z",
      seed_only: true
    )
    assert_equal 1, @store.record_post(
      locale: "en", guid: "https://rubyspins.org/blog/new/", title: "New Post",
      url: "https://rubyspins.org/blog/new/", summary: "Fast SQL", published_at: "2026-12-26T00:00:00Z"
    )
    # Recording same post again is idempotent
    assert_equal 0, @store.record_post(
      locale: "en", guid: "https://rubyspins.org/blog/new/", title: "New Post",
      url: "https://rubyspins.org/blog/new/", summary: "Fast SQL", published_at: "2026-12-26T00:00:00Z"
    )
    mail = @store.next_due_mail
    assert_equal "alice@example.com", mail["to_email"]
    assert_equal "Ruby Spins: New Post", mail["subject"]

    # One-click POST unsubscribe (RFC 8058)
    u_res = @client.request("POST", "/unsubscribe/#{en_sub["unsub_token"]}")
    assert_equal 200, u_res.status
    assert_includes u_res.body, "unsubscribed"
    assert_equal "unsubscribed", @store.subscribers.where(email: "alice@example.com").first["status"]

    # Invalid token -> 404
    assert_equal 404, @client.get("/confirm/nope").status
    assert_equal 404, @client.get("/unsubscribe/nope").status
  end

  def test_honeypot_invalid_email_and_rate_limit
    # Honeypot silently returns 200 and writes nothing
    bot = @client.request(
      "POST",
      "/subscribe",
      headers: { "Content-Type" => "application/x-www-form-urlencoded" },
      body: "email=bot%40spam.test&website=http%3A%2F%2Fspam.test"
    )
    assert_equal 200, bot.status
    assert_equal 0, @store.subscribers.count

    # Invalid email returns 422
    bad = @client.request(
      "POST",
      "/subscribe",
      headers: { "Content-Type" => "application/json" },
      body: JSON.generate({ email: "not-an-email" })
    )
    assert_equal 422, bad.status

    # Rate limit triggers 429
    SpinLetterApp.rate_limiter.clear
    SpinLetter::Config.rate_limit_max.times do |i|
      r = @client.request(
        "POST",
        "/subscribe",
        headers: { "Content-Type" => "application/json", "CF-Connecting-IP" => "198.51.100.7" },
        body: JSON.generate({ email: "u#{i}@example.com" })
      )
      assert_equal 200, r.status
    end
    limited = @client.request(
      "POST",
      "/subscribe",
      headers: { "Content-Type" => "application/json", "CF-Connecting-IP" => "198.51.100.7" },
      body: JSON.generate({ email: "over@example.com" })
    )
    assert_equal 429, limited.status
    assert_equal JSON.generate({ ok: false, error: "rate_limited" }), limited.body
  end

  def test_an_ipv6_visitor_cannot_dodge_the_limit_within_one_network
    statuses = (0..SpinLetter::Config.rate_limit_max).map do |i|
      @client.request(
        "POST",
        "/subscribe",
        headers: { "Content-Type" => "application/json", "CF-Connecting-IP" => "2001:db8:1:2::#{i}" },
        body: JSON.generate({ email: "v#{i}@example.com" })
      ).status
    end
    assert_equal [200, 429], statuses.last(2)
  end

  # Raises what it is told to, or takes the message.
  class FakeDelivery
    attr_reader :messages
    attr_accessor :error

    def initialize = @messages = []

    def deliver(message)
      raise @error if @error

      @messages << message
    end
  end

  def test_what_each_mail_error_does_to_the_queue
    queue_confirmation("a@example.com")
    delivery = FakeDelivery.new
    mailer = SpinLetter::Mailer.new(delivery:)

    delivery.error = SpinMail::TemporaryError.new("450 greylisted")
    assert_equal 1, mailer.deliver_pending(@store)
    row = @store.outbox.first
    assert_equal ["pending", 1, "450 greylisted"], [row["status"], row["attempts"], row["last_error"]]

    @store.outbox.update(next_attempt_at: 0)
    delivery.error = SpinMail::PermanentError.new("550 no such user")
    assert_equal 1, mailer.deliver_pending(@store)
    assert_equal ["failed", 2], [@store.outbox.first["status"], @store.outbox.first["attempts"]]
  end

  def test_a_relay_problem_keeps_the_queue_and_pauses
    queue_confirmation("a@example.com")
    delivery = FakeDelivery.new
    mailer = SpinLetter::Mailer.new(delivery:)
    delivery.error = SpinMail::RelayError.new("login refused")
    _out, err = capture_io { assert_equal 0, mailer.deliver_pending(@store) }
    assert_includes err, "login refused"
    assert_equal ["pending", 0], [@store.outbox.first["status"], @store.outbox.first["attempts"]]

    delivery.error = nil
    assert_equal 0, mailer.deliver_pending(@store) # still paused
    assert_equal 1, SpinLetter::Mailer.new(delivery:).deliver_pending(@store)
  end

  def test_the_message_a_reader_gets
    queue_confirmation("a@example.com")
    delivery = FakeDelivery.new
    SpinLetter::Mailer.new(delivery:).deliver_pending(@store)
    raw = delivery.messages.first.to_s
    assert_includes raw, "From: Ruby Spins <blog@rubyspins.org>\r\nTo: a@example.com\r\n"
    assert_includes raw, "multipart/alternative"
    row = @store.outbox.first
    refute_empty row["list_unsubscribe"]
    assert_includes raw.gsub("\r\n ", " "), "List-Unsubscribe: #{row["list_unsubscribe"]}\r\nList-Unsubscribe-Post: List-Unsubscribe=One-Click\r\n"
  end

  def test_daily_limit_sends_confirmations_first_and_keeps_room_for_them
    @store.subscribe("reader@example.com")
    @store.confirm(@store.subscribers.first["confirm_token"])
    @store.outbox.delete
    6.times do |i|
      @store.record_post(locale: "en", guid: "p#{i}", title: "Post #{i}", url: "https://example.com/#{i}",
        summary: "", published_at: "2026-12-27")
    end
    queue_confirmation("new@example.com")
    mailer = SpinLetter::Mailer.new(delivery: FakeDelivery.new, daily_limit: 5)

    # The confirmation and three posts, then posts wait: four fifths of five are used.
    assert_equal 4, mailer.deliver_pending(@store)
    assert_equal "sent", @store.outbox.where(to_email: "new@example.com").first["status"]
    assert_equal 3, @store.outbox.where(status: "pending").count

    queue_confirmation("late@example.com")
    queue_confirmation("later@example.com")
    assert_equal 1, mailer.deliver_pending(@store)
    assert_equal 0, mailer.deliver_pending(@store)

    # Yesterday's emails don't count.
    @store.outbox.where(status: "sent").update(sent_at: "2026-01-01 00:00:00.000000")
    assert_equal 4, mailer.deliver_pending(@store)
  end

  def test_a_post_email_escapes_what_the_feed_says
    html = post_email("A <b> & \"c\"", "https://example.com/?a=1&b=2", "1 < 2", "")
    assert_includes html, "A &lt;b&gt; &amp; &quot;c&quot;</a></h1>"
    assert_includes html, "href=\"https://example.com/?a=1&amp;b=2\""
    assert_includes html, "1 &lt; 2</p>"
    assert_includes html, "<a href=\"https://example.com/u\""
    assert_equal 1, html.scan("<img").length # the logo, and no empty picture
  end

  def test_a_post_email_opens_with_its_picture
    html = post_email("A", "https://example.com/a", "", "https://example.com/a.jpg")
    assert_includes html, "<a href=\"https://example.com/a\"><img src=\"https://example.com/a.jpg\""
  end

  def test_a_new_post_is_mailed_with_its_picture
    @store.subscribe("reader@example.com")
    @store.confirm(@store.subscribers.first["confirm_token"])
    @store.outbox.delete
    @store.record_post(locale: "en", guid: "p", title: "Post", url: "https://example.com/p", summary: "Short.",
      published_at: "2027-01-02", image: "https://example.com/p.jpg")
    row = @store.outbox.first
    assert_includes row["html_body"], "src=\"https://example.com/p.jpg\""
    assert_includes row["text_body"], "Post\n\nShort.\n\nRead the post:\nhttps://example.com/p\n"
  end

  # Net::HTTP hands over bytes, which don't mix with Japanese text until they're marked as UTF-8.
  def test_a_japanese_post_travels_from_the_feed_to_the_outbox
    @store.subscribe("taro@example.jp", locale: "ja")
    @store.confirm(@store.subscribers.first["confirm_token"])
    @store.outbox.delete
    xml = "<feed><entry><title>約束</title><id>https://example.jp/a</id><summary>短い。</summary></entry></feed>"
    serve_once(xml) { |url| assert_equal 1, SpinLetter::Feed.sync_one(@store, "ja", url) }
    row = @store.outbox.first
    assert_equal "Ruby Spins: 約束", row["subject"]
    assert_includes row["html_body"], "短い。</p>"
  end

  def test_emails_speak_the_readers_language
    en = SpinLetter::Emails.confirmation(locale: "en", confirm_url: "https://example.com/c")
    ja = SpinLetter::Emails.confirmation(locale: "ja", confirm_url: "https://example.com/c")
    assert_includes en, "Confirm subscription</a>"
    assert_includes en, "href=\"https://rubyspins.org/blog/\""
    assert_includes ja, "<html lang=\"ja\">"
    assert_includes ja, "購読を確定する</a>"
    assert_includes ja, "href=\"https://rubyspins.org/ja/blog/\""
  end

  def test_atom_feed_parser
    xml = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <feed xmlns="http://www.w3.org/2005/Atom" xml:lang="en">
        <title>Ruby Spins: Blog</title>
        <entry>
          <title>Beautiful SQL &amp; Fast Ruby</title>
          <link href="https://rubyspins.org/blog/beautiful-sql/" />
          <id>https://rubyspins.org/blog/beautiful-sql/</id>
          <updated>2026-12-26T00:00:00Z</updated>
          <summary>A &lt;b&gt;fast&lt;/b&gt; ORM.</summary>
          <media:thumbnail url="https://rubyspins.org/assets/og.jpg?a=1&amp;b=2" />
        </entry>
      </feed>
    XML
    entries = SpinLetter::Feed.parse(xml)
    assert_equal 1, entries.length
    assert_equal "Beautiful SQL & Fast Ruby", entries[0].title
    assert_equal "https://rubyspins.org/blog/beautiful-sql/", entries[0].url
    assert_equal "A <b>fast</b> ORM.", entries[0].summary
    assert_equal "https://rubyspins.org/assets/og.jpg?a=1&b=2", entries[0].image
    assert_equal "", SpinLetter::Feed.parse(xml.sub(/<media:.*$/, ""))[0].image
  end

  private

  def serve_once(body)
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      client = server.accept
      nil until client.gets == "\r\n"
      client.write "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
      client.close
    end
    yield "http://127.0.0.1:#{server.addr[1]}/feed.xml"
  ensure
    thread&.join(5)
    server&.close
  end

  def post_email(*fields) = SpinLetter::Emails.post(SpinLetter::Emails::Post.new(*fields), locale: "en", unsubscribe_url: "https://example.com/u")

  def queue_confirmation(email) = @store.subscribe(email)
end

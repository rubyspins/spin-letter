# frozen_string_literal: true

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
    SpinLetterApp.limiter.reset!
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
    pem, _txt = SpinLetter::Mailer.generate_dkim_key(bits: 1024)
    mailer = SpinLetter::Mailer.new(mode: "file", mail_dir: File.join(@tmp, "mail"), dkim_key_pem: pem)
    assert_equal 2, mailer.deliver_pending(@store)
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
    SpinLetterApp.limiter.reset!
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
  end

  def test_dkim_signature_verifies_cryptographically_with_japanese_utf8
    pem, txt = SpinLetter::Mailer.generate_dkim_key(bits: 1024)
    assert_match(/\Av=DKIM1; k=rsa; p=[A-Za-z0-9+\/=]+\z/, txt)
    pub_der = txt.sub(/\Av=DKIM1; k=rsa; p=/, "").unpack1("m0")
    pub_key = OpenSSL::PKey::RSA.new(pub_der)

    mailer = SpinLetter::Mailer.new(
      mode: "file",
      mail_dir: File.join(@tmp, "mail"),
      dkim_domain: "rubyspins.org",
      dkim_selector: "s1",
      dkim_key_pem: pem
    )
    raw = mailer.build_message(
      to: "reader@example.jp",
      subject: "Ruby Spins: ORM のコストを払わずに、美しい SQL を書く",
      text: "こんにちは！\n記事はこちら: https://rubyspins.org/ja/blog/",
      html: "<p>こんにちは！</p>",
      list_unsubscribe: "<https://subscribe.rubyspins.org/unsubscribe/tok123>"
    )

    head_part, body_part = raw.split("\r\n\r\n", 2)
    header_lines = head_part.split("\r\n")
    dkim_line = header_lines.first
    assert dkim_line.start_with?("DKIM-Signature: ")
    dkim_val = dkim_line.sub(/\ADKIM-Signature: /, "")
    tags = {}
    dkim_val.split("; ").each do |pair|
      k, v = pair.split("=", 2)
      tags[k] = v
    end

    # Verify body hash (relaxed)
    canon_body = body_part.split("\r\n", -1).map { |l| l.gsub(/[ \t]+/, " ").sub(/[ \t]+\z/, "") }
    canon_body.pop while !canon_body.empty? && canon_body.last.empty?
    expected_bh = [OpenSSL::Digest::SHA256.digest("#{canon_body.join("\r\n")}\r\n")].pack("m0")
    assert_equal expected_bh, tags["bh"]

    # Verify RSA-SHA256 signature over signed headers + dkim-signature prefix
    signed_headers = header_lines[1..].map do |line|
      k, v = line.split(":", 2)
      "#{k.downcase.strip}:#{v.gsub(/[ \t]+/, " ").strip}"
    end
    dkim_without_b = dkim_val.sub(/b=.*\z/, "b=")
    signed_headers << "dkim-signature:#{dkim_without_b.gsub(/[ \t]+/, " ").strip}"
    sig_bytes = tags["b"].unpack1("m0")
    assert pub_key.verify(OpenSSL::Digest::SHA256.new, sig_bytes, signed_headers.join("\r\n"))
  end

  def test_smtp_client_delivery_dot_stuffing_and_error_classification
    received = []
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    mode = :ok

    thread = Thread.new do
      3.times do
        client = server.accept
        client.write("220 mock.local ESMTP\r\n")
        in_data = false
        data_buf = +""
        while (line = client.gets)
          if in_data
            if line == ".\r\n"
              in_data = false
              received << data_buf
              client.write("250 2.0.0 queued\r\n")
            else
              data_buf << line
            end
          elsif line.start_with?("EHLO ")
            client.write("250-mock.local\r\n250 SIZE 10485760\r\n")
          elsif line.start_with?("MAIL FROM:")
            client.write("250 OK\r\n")
          elsif line.start_with?("RCPT TO:")
            case mode
            when :ok then client.write("250 OK\r\n")
            when :temp then client.write("450 4.2.0 greylisted\r\n")
            when :perm then client.write("550 5.1.1 user unknown\r\n")
            end
          elsif line.start_with?("DATA")
            in_data = true
            client.write("354 go ahead\r\n")
          elsif line.start_with?("QUIT")
            client.write("221 bye\r\n")
            break
          end
        end
        client.close
      end
    end

    mailer = SpinLetter::Mailer.new(mode: "smtp", smtp_host: "127.0.0.1", smtp_port: port)

    # 1. Successful delivery
    mailer.deliver(to: "ok@example.com", subject: "Hello", text: ".leading dot\nhi", html: "<p>hi</p>")
    assert_equal 1, received.length
    assert_includes received.first, "Subject: Hello"

    # 2. Temporary 4xx error -> TemporaryError (retried with backoff)
    mode = :temp
    assert_raises(SpinLetter::Mailer::TemporaryError) do
      mailer.deliver(to: "temp@example.com", subject: "Hi", text: "hi", html: "<p>hi</p>")
    end

    # 3. Permanent 5xx error -> PermanentError (marked failed immediately)
    mode = :perm
    assert_raises(SpinLetter::Mailer::PermanentError) do
      mailer.deliver(to: "perm@example.com", subject: "Hi", text: "hi", html: "<p>hi</p>")
    end

    thread.join(3)
  ensure
    server&.close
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
        </entry>
      </feed>
    XML
    entries = SpinLetter::Feed.parse(xml)
    assert_equal 1, entries.length
    assert_equal "Beautiful SQL & Fast Ruby", entries[0].title
    assert_equal "https://rubyspins.org/blog/beautiful-sql/", entries[0].url
    assert_equal "A <b>fast</b> ORM.", entries[0].summary
  end
end

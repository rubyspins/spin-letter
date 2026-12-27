# frozen_string_literal: true

require "fileutils"
require "openssl"
require "resolv"
require "securerandom"
require "socket"
require "time"
require_relative "config"

module SpinLetter
  # RFC 5322 + MIME + RFC 6376 DKIM (relaxed/relaxed, rsa-sha256) + SMTP client.
  # Delivers through an SMTP relay (port 587, verified STARTTLS), directly to recipient MX
  # servers over port 25 with opportunistic STARTTLS, or to .eml files in development and tests.
  class Mailer
    class DeliveryError < StandardError; end
    class PermanentError < DeliveryError; end
    class TemporaryError < DeliveryError; end
    # The relay itself is unreachable, untrusted or refuses our login: no message is at fault.
    class RelayError < TemporaryError; end

    RELAY_PAUSE = 60 # seconds without a new try after a relay problem

    def initialize(
      mode: Config.mail_mode,
      mail_dir: Config.mail_dir,
      from_email: Config.mail_from_email,
      from_name: Config.mail_from_name,
      helo: Config.mail_helo,
      dkim_domain: Config.dkim_domain,
      dkim_selector: Config.dkim_selector,
      dkim_key_pem: nil,
      dkim_key_path: Config.dkim_key_path,
      smtp_host: Config.smtp_host,
      smtp_port: Config.smtp_port,
      smtp_user: Config.smtp_user,
      smtp_pass: Config.smtp_pass,
      daily_limit: Config.mail_daily_limit
    )
      @mode = mode
      @mail_dir = mail_dir
      @from_email = from_email
      @from_name = from_name
      @helo = helo
      @dkim_domain = dkim_domain
      @dkim_selector = dkim_selector
      @dkim_key = load_dkim_key(dkim_key_pem, dkim_key_path)
      @smtp_host = smtp_host
      @smtp_port = smtp_port
      @smtp_user = smtp_user
      @smtp_pass = smtp_pass
      @daily_limit = daily_limit
      @paused_until = 0
    end

    # Generates a 2048-bit RSA DKIM keypair and returns [private_pem, dns_txt_value].
    def self.generate_dkim_key(bits: 2048)
      key = OpenSSL::PKey::RSA.new(bits)
      priv_b64 = [key.to_der].pack("m0")
      lines = []
      i = 0
      while i < priv_b64.length
        lines << priv_b64[i, 64]
        i += 64
      end
      pem = "-----BEGIN RSA PRIVATE KEY-----\n#{lines.join("\n")}\n-----END RSA PRIVATE KEY-----\n"
      pub_b64 = [key.public_key.to_der].pack("m0")
      [pem, "v=DKIM1; k=rsa; p=#{pub_b64}"]
    end

    # Builds the complete RFC 5322 message (with CRLF endings and DKIM-Signature when configured).
    def build_message(to:, subject:, text:, html:, list_unsubscribe: "", date: Time.now.utc, message_id: nil)
      boundary = "sp_#{SecureRandom.hex(12)}"
      msg_id = message_id || "<#{SecureRandom.hex(16)}@#{@dkim_domain}>"
      from_hdr = format_address(@from_name, @from_email)

      headers = [
        ["From", from_hdr],
        ["To", sanitize_header(to)],
        ["Subject", encode_header(subject)],
        ["Date", date.utc.rfc2822],
        ["Message-ID", msg_id],
        ["MIME-Version", "1.0"],
        ["Content-Type", "multipart/alternative; boundary=\"#{boundary}\""]
      ]
      unless list_unsubscribe.nil? || list_unsubscribe.empty?
        headers << ["List-Unsubscribe", sanitize_header(list_unsubscribe)]
        headers << ["List-Unsubscribe-Post", "List-Unsubscribe=One-Click"]
      end

      body = build_multipart_body(boundary, text.to_s, html.to_s)
      if @dkim_key
        dkim_hdr = sign_dkim(headers, body)
        headers = [["DKIM-Signature", dkim_hdr]] + headers
      end

      header_text = headers.map { |k, v| "#{k}: #{v}" }.join("\r\n")
      "#{header_text}\r\n\r\n#{body}"
    end

    # Delivers one outbox row according to @mode ("file", "direct", or "smtp").
    def deliver(to:, subject:, text:, html:, list_unsubscribe: "")
      raw = build_message(
        to: to,
        subject: subject,
        text: text,
        html: html,
        list_unsubscribe: list_unsubscribe
      )
      case @mode
      when "file"
        deliver_to_file(to, raw)
      when "direct"
        deliver_direct(to, raw)
      when "smtp"
        deliver_via_relay(to, raw)
      else
        raise ArgumentError, "unknown MAIL_MODE: #{@mode.inspect} (expected file, direct, or smtp)"
      end
      raw
    end

    # Delivers the due outbox entries, confirmations before posts. Returns number processed.
    # A relay problem leaves the queue as it was and pauses delivery for a minute.
    def deliver_pending(store, limit: 25)
      count = 0
      return count if Time.now.to_i < @paused_until
      while count < limit
        priority = sendable_priority(store)
        break if priority.nil?
        row = store.next_due_mail(max_priority: priority)
        break if row.nil?
        begin
          deliver(
            to: row["to_email"],
            subject: row["subject"],
            text: row["text_body"],
            html: row["html_body"],
            list_unsubscribe: row["list_unsubscribe"]
          )
          store.mark_sent(row["id"])
        rescue RelayError => e
          warn "spin-letter: mail relay: #{e.message}"
          @paused_until = Time.now.to_i + RELAY_PAUSE
          break
        rescue PermanentError => e
          store.mark_retry_or_fail(row["id"], e.message, permanent: true)
        rescue TemporaryError, StandardError => e
          store.mark_retry_or_fail(row["id"], e.message, permanent: false)
        end
        count += 1
      end
      count
    end

    private

    # The last priority that may still go out today (UTC), or nil at the daily limit. Posts stop
    # at four fifths of it, so that new readers still get their confirmation.
    def sendable_priority(store)
      return Store::POST if @daily_limit <= 0
      sent = store.sent_since(Time.now.utc.strftime("%Y-%m-%d"))
      return nil if sent >= @daily_limit
      sent >= @daily_limit * 4 / 5 ? Store::CONFIRMATION : Store::POST
    end

    def load_dkim_key(pem, path)
      return OpenSSL::PKey::RSA.new(pem) if pem && !pem.empty?
      return nil if path.nil? || path.empty? || !File.exist?(path)
      OpenSSL::PKey::RSA.new(File.read(path))
    end

    def deliver_to_file(to, raw)
      FileUtils.mkdir_p(@mail_dir)
      safe = to.gsub(/[^a-zA-Z0-9._@-]/, "_")
      file = File.join(@mail_dir, "#{Time.now.utc.strftime("%Y%m%dT%H%M%S")}_#{SecureRandom.hex(4)}_#{safe}.eml")
      File.write(file, raw)
      file
    end

    def deliver_direct(to, raw)
      domain = to.split("@", 2)[1]
      raise PermanentError, "invalid recipient domain: #{to}" if domain.nil? || domain.empty?
      hosts = resolve_mx(domain)
      raise TemporaryError, "no MX or A records for #{domain}" if hosts.empty?

      last_error = nil
      hosts.each do |mx_host|
        begin
          smtp_send(host: mx_host, port: 25, to: to, raw: raw, auth: false)
          return true
        rescue PermanentError
          raise
        rescue StandardError => e
          last_error = e
        end
      end
      raise TemporaryError, "all MX hosts failed for #{domain}: #{last_error&.message}"
    end

    def deliver_via_relay(to, raw)
      raise RelayError, "SMTP_HOST is not set" if @smtp_host.empty?
      smtp_send(host: @smtp_host, port: @smtp_port, to: to, raw: raw, auth: !@smtp_user.empty?)
    rescue PermanentError => e
      # Relays also answer 5xx when the account is over its quota.
      raise TemporaryError, e.message if e.message.match?(/quota|rate limit/i)
      raise
    end

    def resolve_mx(domain)
      mx = []
      Resolv::DNS.open do |dns|
        dns.timeouts = 5
        records = dns.getresources(domain, Resolv::DNS::Resource::IN::MX)
        mx = records.sort_by { |r| r.preference }.map { |r| r.exchange.to_s }
        if mx.empty?
          a_records = dns.getresources(domain, Resolv::DNS::Resource::IN::A)
          mx = [domain] unless a_records.empty?
        end
      end
      mx
    rescue StandardError => e
      raise TemporaryError, "DNS lookup failed for #{domain}: #{e.message}"
    end

    def smtp_send(host:, port:, to:, raw:, auth:)
      sock = auth ? open_relay(host, port) : open_tcp(host, port)
      begin
        expect_code(sock, 220)
        caps = smtp_command(sock, "EHLO #{@helo}", 250)
        if caps.include?("STARTTLS")
          smtp_command(sock, "STARTTLS", 220)
          sock = start_tls(sock, host, verify: auth)
          smtp_command(sock, "EHLO #{@helo}", 250)
        elsif auth
          raise RelayError, "#{host} offers no STARTTLS; not sending the password"
        end
        log_in(sock) if auth

        smtp_command(sock, "MAIL FROM:<#{@from_email}>", 250)
        smtp_command(sock, "RCPT TO:<#{to}>", [250, 251])
        smtp_command(sock, "DATA", 354)
        sock.write(dot_stuff(raw))
        sock.write("\r\n.\r\n")
        sock.flush
        expect_code(sock, 250)
        begin
          sock.write("QUIT\r\n")
          sock.flush
        rescue StandardError
          nil
        end
      ensure
        sock.close rescue nil
      end
      true
    end

    # MX servers often have certificates for other names, so only a relay's is verified.
    def start_tls(sock, host, verify:)
      ctx = OpenSSL::SSL::SSLContext.new
      if verify
        store = OpenSSL::X509::Store.new
        store.set_default_paths
        ctx.cert_store = store
        ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
      else
        ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
      end
      ssl = OpenSSL::SSL::SSLSocket.new(sock, ctx)
      ssl.hostname = host
      ssl.sync_close = true
      ssl.connect
      ssl.post_connection_check(host) if verify
      ssl
    rescue OpenSSL::SSL::SSLError => e
      raise RelayError, "TLS with #{host} failed: #{e.message}" if verify
      raise
    end

    def log_in(sock)
      token = ["\0#{@smtp_user}\0#{@smtp_pass}"].pack("m0")
      smtp_command(sock, "AUTH PLAIN #{token}", 235)
    rescue DeliveryError => e
      raise RelayError, "login refused: #{e.message}"
    end

    def open_relay(host, port)
      open_tcp(host, port)
    rescue TemporaryError => e
      raise RelayError, e.message
    end

    def open_tcp(host, port)
      TCPSocket.new(host, port)
    rescue StandardError => e
      raise TemporaryError, "cannot connect to #{host}:#{port}: #{e.message}"
    end

    def smtp_command(sock, line, expected)
      sock.write("#{line}\r\n")
      sock.flush
      expect_code(sock, expected)
    end

    def expect_code(sock, expected)
      allowed = expected.is_a?(Array) ? expected : [expected]
      lines = []
      code = nil
      loop do
        raw_line = sock.gets
        raise TemporaryError, "unexpected EOF from SMTP server" if raw_line.nil?
        line = raw_line.chomp
        lines << line
        if line.length >= 4 && line[3] == "-"
          next
        end
        code = line[0, 3].to_i
        break
      end
      text = lines.join(" | ")
      return text if allowed.include?(code)
      raise PermanentError, "SMTP #{code}: #{text}" if code >= 500 && code < 600
      raise TemporaryError, "SMTP #{code}: #{text}"
    end

    def dot_stuff(raw)
      raw.split("\r\n", -1).map { |line| line.start_with?(".") ? ".#{line}" : line }.join("\r\n")
    end

    def build_multipart_body(boundary, text, html)
      text_b64 = wrap_base64(text.b)
      html_b64 = wrap_base64(html.b)
      [
        "--#{boundary}",
        "Content-Type: text/plain; charset=UTF-8",
        "Content-Transfer-Encoding: base64",
        "",
        text_b64,
        "--#{boundary}",
        "Content-Type: text/html; charset=UTF-8",
        "Content-Transfer-Encoding: base64",
        "",
        html_b64,
        "--#{boundary}--",
        ""
      ].join("\r\n")
    end

    def wrap_base64(bytes)
      encoded = [bytes].pack("m0")
      out = []
      i = 0
      while i < encoded.length
        out << encoded[i, 76]
        i += 76
      end
      out.join("\r\n")
    end

    def format_address(name, email)
      return "<#{email}>" if name.nil? || name.empty?
      "#{encode_header(name)} <#{email}>"
    end

    def sanitize_header(str)
      str.to_s.gsub(/[\r\n]+/, " ").strip
    end

    def encode_header(str)
      clean = sanitize_header(str)
      return clean if clean.ascii_only?
      "=?UTF-8?B?#{[clean.b].pack("m0")}?="
    end

    # RFC 6376 relaxed/relaxed RSA-SHA256 DKIM signature.
    def sign_dkim(headers, body)
      canon_body = canonicalize_body_relaxed(body)
      bh = [OpenSSL::Digest::SHA256.digest(canon_body)].pack("m0")
      h_names = headers.map { |k, _| k.downcase }

      dkim_prefix = "v=1; a=rsa-sha256; c=relaxed/relaxed; d=#{@dkim_domain}; " \
                    "s=#{@dkim_selector}; h=#{h_names.join(":")}; bh=#{bh}; b="

      signing_lines = headers.map { |k, v| canonicalize_header_relaxed(k, v) }
      signing_lines << canonicalize_header_relaxed("DKIM-Signature", dkim_prefix)
      signing_input = signing_lines.join("\r\n")

      sig = @dkim_key.sign(OpenSSL::Digest::SHA256.new, signing_input)
      "#{dkim_prefix}#{[sig].pack("m0")}"
    end

    def canonicalize_header_relaxed(name, value)
      unfolded = value.to_s.gsub(/\r?\n[ \t]+/, " ").gsub(/[ \t]+/, " ").strip
      "#{name.downcase.strip}:#{unfolded}"
    end

    def canonicalize_body_relaxed(body)
      lines = body.split("\r\n", -1).map { |l| l.gsub(/[ \t]+/, " ").sub(/[ \t]+\z/, "") }
      lines.pop while !lines.empty? && lines.last.empty?
      return "" if lines.empty?
      "#{lines.join("\r\n")}\r\n"
    end
  end
end

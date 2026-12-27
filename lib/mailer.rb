# frozen_string_literal: true

require "spin_mail"
require_relative "config"

module SpinLetter
  # Sends the outbox through SpinMail: confirmations first, within the relay's daily limit.
  class Mailer
    RELAY_PAUSE = 60 # seconds without a new try after a relay problem

    # What MAIL_MODE asks for: "smtp" (a relay) or "file" (.eml files, for development and tests).
    def self.delivery
      case Config.mail_mode
      when "file" then SpinMail::FileDelivery.new(Config.mail_dir)
      when "smtp"
        SpinMail::SMTP.new(host: Config.smtp_host, port: Config.smtp_port, user: Config.smtp_user,
                           password: Config.smtp_pass, helo: Config.mail_helo)
      else raise ArgumentError, "unknown MAIL_MODE: #{Config.mail_mode.inspect} (expected smtp or file)"
      end
    end

    def initialize(delivery: Mailer.delivery, daily_limit: Config.mail_daily_limit)
      @delivery = delivery
      @daily_limit = daily_limit
      @paused_until = 0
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
          @delivery.deliver(message(row))
          store.mark_sent(row["id"])
        rescue SpinMail::RelayError => e
          warn "spin-letter: mail relay: #{e.message}"
          @paused_until = Time.now.to_i + RELAY_PAUSE
          break
        rescue SpinMail::PermanentError => e
          store.mark_retry_or_fail(row["id"], e.message, permanent: true)
        rescue StandardError => e
          store.mark_retry_or_fail(row["id"], e.message, permanent: false)
        end
        count += 1
      end
      count
    end

    private

    def message(row)
      headers = {}
      unsubscribe = row["list_unsubscribe"].to_s
      unless unsubscribe.empty?
        headers["List-Unsubscribe"] = unsubscribe
        headers["List-Unsubscribe-Post"] = "List-Unsubscribe=One-Click"
      end
      SpinMail::Message.new(from: "#{Config.mail_from_name} <#{Config.mail_from_email}>", to: row["to_email"].to_s,
                            subject: row["subject"].to_s, text: row["text_body"].to_s, html: row["html_body"].to_s,
                            headers: headers)
    end

    # The last priority that may still go out today (UTC), or nil at the daily limit. Posts stop
    # at four fifths of it, so that new readers still get their confirmation.
    def sendable_priority(store)
      return Store::POST if @daily_limit <= 0
      sent = store.sent_since(Time.now.utc.strftime("%Y-%m-%d"))
      return nil if sent >= @daily_limit
      sent >= @daily_limit * 4 / 5 ? Store::CONFIRMATION : Store::POST
    end
  end
end

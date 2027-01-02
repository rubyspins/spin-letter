require_relative "config"

module SpinLetter
  # The HTML of each email. Mail apps drop <style> and modern CSS, so it's tables and inline styles.
  module Emails
    FONT = "-apple-system,BlinkMacSystemFont,'Segoe UI','Hiragino Sans','Noto Sans JP',Helvetica,Arial,sans-serif".freeze

    # What a post email shows. The image may be empty.
    Post = Struct.new(:title, :url, :summary, :image)

    class << self
      # A new post: its picture, title, summary and a button.
      def post(post, locale:, unsubscribe_url:)
        ja = locale == "ja"
        link = escape(post.url)
        picture = post.image.empty? ? "" : picture_row(link, post.image)
        body = <<~HTML
          #{picture}<tr><td style="padding:28px 32px 32px">
          <h1 style="margin:0 0 12px;font-size:24px;line-height:1.35;font-weight:700"><a href="#{link}" style="color:#18111b;text-decoration:none">#{escape(post.title)}</a></h1>
          <p style="margin:0 0 24px;font-size:16px;line-height:1.65;color:#4a4150">#{escape(post.summary)}</p>
          #{button(link, ja ? "記事を読む" : "Read the post")}
          </td></tr>
        HTML
        reason = ja ? "Ruby Spins ブログを購読されている方にお送りしています。" : "You get this because you subscribed to the Ruby Spins blog."
        footer = "#{reason}<br><a href=\"#{escape(unsubscribe_url)}\" style=\"color:#6f6577\">#{ja ? "購読を解除する" : "Unsubscribe"}</a>"
        layout(locale:, preview: post.summary, body:, footer:)
      end

      # The double opt-in: one button that confirms the address.
      def confirmation(locale:, confirm_url:)
        ja = locale == "ja"
        heading = ja ? "購読の確認" : "Confirm your subscription"
        lead = "Thanks for subscribing to the Ruby Spins blog. Press the button to confirm your address."
        lead = "Ruby Spins ブログのメール購読を申し込んでいただきありがとうございます。下のボタンを押すと購読が確定します。" if ja
        body = <<~HTML
          <tr><td style="padding:28px 32px 32px">
          <h1 style="margin:0 0 12px;font-size:24px;line-height:1.35;font-weight:700;color:#18111b">#{heading}</h1>
          <p style="margin:0 0 24px;font-size:16px;line-height:1.65;color:#4a4150">#{lead}</p>
          #{button(escape(confirm_url), ja ? "購読を確定する" : "Confirm subscription")}
          </td></tr>
        HTML
        footer = ja ? "心当たりがない場合は、このメールをそのまま破棄してください。" : "If you didn't ask for this, you can safely ignore this email."
        layout(locale:, preview: lead, body:, footer:)
      end

      # The card around every email. The preview is the line an inbox shows after the subject.
      def layout(locale:, preview:, body:, footer:)
        site = escape(Config.site_url)
        blog = locale == "ja" ? "#{site}/ja/blog/" : "#{site}/blog/"
        <<~HTML
          <!DOCTYPE html>
          <html lang="#{locale}">
          <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width,initial-scale=1">
          <meta name="color-scheme" content="light">
          <title>Ruby Spins</title>
          </head>
          <body style="margin:0;padding:0;background:#f3ede9">
          <div style="display:none;max-height:0;overflow:hidden">#{escape(preview)}</div>
          <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" bgcolor="#f3ede9" style="background:#f3ede9;font-family:#{FONT}">
          <tr><td align="center" style="padding:24px 12px">
          <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:600px">
          <tr><td style="padding:0 4px 16px">
          <a href="#{blog}" style="color:#18111b;text-decoration:none;font-size:17px;font-weight:700"><img src="#{site}/assets/ruby-spins-avatar.png" width="40" height="40" alt="" style="width:40px;height:40px;border:0;border-radius:50%;vertical-align:middle;margin-right:10px">Ruby Spins</a>
          </td></tr>
          <tr><td bgcolor="#ffffff" style="background:#ffffff;border-radius:14px;overflow:hidden">
          <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0">
          #{body}</table>
          </td></tr>
          <tr><td align="center" style="padding:20px 24px 8px;font-size:13px;line-height:1.7;color:#6f6577">#{footer}</td></tr>
          </table>
          </td></tr>
          </table>
          </body>
          </html>
        HTML
      end

      # The title under it says the same, so the picture needs no words of its own.
      def picture_row(link, image)
        "<tr><td><a href=\"#{link}\"><img src=\"#{escape(image)}\" width=\"600\" alt=\"\" " \
          "style=\"display:block;width:100%;height:auto;border:0;border-radius:14px 14px 0 0\"></a></td></tr>\n"
      end

      def button(link, label)
        "<table role=\"presentation\" cellpadding=\"0\" cellspacing=\"0\" border=\"0\"><tr>" \
          "<td bgcolor=\"#be123c\" style=\"background:#be123c;border-radius:999px\">" \
          "<a href=\"#{link}\" style=\"display:inline-block;padding:13px 26px;font-size:16px;font-weight:600;" \
          "color:#ffffff;text-decoration:none\">#{label}</a></td></tr></table>"
      end

      def escape(str) = str.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub("\"", "&quot;")
    end
  end
end

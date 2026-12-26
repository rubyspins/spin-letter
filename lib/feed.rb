# frozen_string_literal: true

require "net/http"
require "uri"
require_relative "config"

module SpinLetter
  # Fetches and parses Ruby Spins Atom feeds (EN and JA) with zero external dependencies.
  module Feed
    Entry = Struct.new(:guid, :title, :url, :summary, :published_at)

    module_function

    def fetch(url)
      uri = URI.parse(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 10
      http.read_timeout = 10
      res = http.get(uri.request_uri)
      raise "feed HTTP #{res.code} from #{url}" unless res.code.to_i == 200
      res.body.to_s
    end

    def parse(xml)
      entries = []
      xml.scan(/<entry\b[^>]*>(.*?)<\/entry>/m) do |match|
        block = match[0]
        guid = extract_tag(block, "id")
        title = extract_tag(block, "title")
        url = extract_link(block) || guid
        summary = extract_tag(block, "summary")
        updated = extract_tag(block, "updated")
        next if guid.empty? || title.empty?
        entries << Entry.new(guid, title, url, summary, updated)
      end
      entries
    end

    def sync_all(store, seed_only: false)
      total = 0
      [["en", Config.feed_en_url], ["ja", Config.feed_ja_url]].each do |locale, url|
        total += sync_one(store, locale, url, seed_only: seed_only)
      end
      total
    end

    def sync_one(store, locale, url, seed_only: false)
      xml = fetch(url)
      entries = parse(xml)
      queued = 0
      # Process oldest to newest so subscriber inboxes see chronological order.
      entries.reverse.each do |entry|
        queued += store.record_post(
          locale: locale,
          guid: entry.guid,
          title: entry.title,
          url: entry.url,
          summary: entry.summary,
          published_at: entry.published_at,
          seed_only: seed_only
        )
      end
      queued
    end

    def extract_tag(block, tag)
      m = block.match(/<#{tag}\b[^>]*>(.*?)<\/#{tag}>/m)
      return "" if m.nil?
      unescape_xml(m[1].strip)
    end

    def extract_link(block)
      m = block.match(/<link\b[^>]*\bhref="([^"]+)"/)
      m ? unescape_xml(m[1]) : nil
    end

    def unescape_xml(str)
      str.gsub("&lt;", "<")
         .gsub("&gt;", ">")
         .gsub("&quot;", "\"")
         .gsub("&apos;", "'")
         .gsub("&amp;", "&")
    end
  end
end

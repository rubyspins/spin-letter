# frozen_string_literal: true

# Entry point on both CRuby and native Spinel builds:
#
#   bundle exec road-build server.rb -o build/spin-letter --gem spin-mail
#   build/spin-letter migrate
#   build/spin-letter sync-feed --seed
#   PORT=4108 build/spin-letter serve
#   build/spin-letter worker
require "json"
require_relative "app"
require "road/server"
require "road/worker"
require "road/cli"

cli = Road::CLI.new("spin-letter", revision: ENV.fetch("SPIN_LETTER_REVISION", "dev"))

cli.command("serve", "Serve HTTP until SIGTERM") do |_args|
  SpinLetterApp.store
  Road::Server.from_env(SpinLetterApp.handler).run
  0
end

cli.command("migrate", "Back up SQLite, then apply pending migrations") do |_args|
  path = SpinLetter::Config.db_path
  backup = File.exist?(path) ? "#{path}.pre-migrate-#{Time.now.to_i}" : nil
  store = SpinLetter::Store.open(path)
  version = store.migrate(backup: backup)
  puts "spin-letter: backup written to #{backup}" if backup && File.exist?(backup)
  puts "spin-letter: #{path} at schema version #{version}"
  store.close
  0
end

cli.command("sync-feed", "Fetch EN/JA Atom feeds and queue new posts (--seed marks existing posts sent)") do |args|
  seed_only = args.include?("--seed")
  store = SpinLetter::Store.open(SpinLetter::Config.db_path)
  queued = SpinLetter::Feed.sync_all(store, seed_only: seed_only)
  puts "spin-letter: sync-feed#{seed_only ? " (seed)" : ""} queued #{queued} email(s)"
  store.close
  0
end

cli.command("worker", "Deliver outbox mail and poll Atom feeds until SIGTERM") do |_args|
  store = SpinLetter::Store.open(SpinLetter::Config.db_path)
  mailer = SpinLetter::Mailer.new
  poll_every = SpinLetter::Config.feed_poll_seconds
  last_poll = 0
  puts "spin-letter worker: mode=#{SpinLetter::Config.mail_mode} poll=#{poll_every}s"
  $stdout.flush
  worker = Road::Worker.new("spin-letter worker", interval: 2.0)
  status = worker.run do
    now = Time.now.to_i
    if poll_every > 0 && (now - last_poll) >= poll_every
      last_poll = now
      begin
        queued = SpinLetter::Feed.sync_all(store)
        puts "spin-letter worker: feed sync queued #{queued} email(s)" if queued > 0
      rescue StandardError => e
        warn "spin-letter worker: feed sync failed: #{e.message}"
      end
    end
    mailer.deliver_pending(store) > 0
  end
  store.close
  status
end

cli.command("stats", "Print subscriber and outbox counts as JSON") do |_args|
  store = SpinLetter::Store.open(SpinLetter::Config.db_path)
  puts JSON.generate(store.stats)
  store.close
  0
end

cli.routes(SpinLetterApp.router)
cli.default("serve")
exit cli.run(ARGV)

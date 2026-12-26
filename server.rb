# frozen_string_literal: true

# Entry point on both CRuby and native Spinel builds:
#
#   bundle exec road-build server.rb -o build/spin-letter
#   build/spin-letter migrate
#   build/spin-letter dkim-keygen /data
#   build/spin-letter sync-feed --seed
#   PORT=4108 build/spin-letter serve
#   build/spin-letter worker
require "fileutils"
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

cli.command("dkim-keygen", "Generate a 2048-bit RSA DKIM keypair and print DNS records") do |args|
  dir = args[0] || "data"
  FileUtils.mkdir_p(dir)
  key_path = File.join(dir, "dkim.pem")
  if File.exist?(key_path)
    warn "spin-letter: refusing to overwrite existing #{key_path}"
    next 1
  end
  pem, txt = SpinLetter::Mailer.generate_dkim_key
  File.write(key_path, pem)
  File.chmod(0o600, key_path)
  domain = SpinLetter::Config.dkim_domain
  selector = SpinLetter::Config.dkim_selector
  puts "Wrote private key to #{key_path} (chmod 0600)"
  puts ""
  puts "Add these DNS records for #{domain}:"
  puts "  DKIM TXT  #{selector}._domainkey.#{domain}"
  puts "            #{txt}"
  puts "  SPF  TXT  #{domain}"
  puts "            v=spf1 ip4:<YOUR_VULTR_IP> -all"
  puts "  DMARC TXT _dmarc.#{domain}"
  puts "            v=DMARC1; p=quarantine; adkim=r; aspf=r"
  puts "  PTR  (in Vultr panel for <YOUR_VULTR_IP>): #{SpinLetter::Config.mail_helo}"
  puts "  A    #{SpinLetter::Config.mail_helo} -> <YOUR_VULTR_IP> (DNS only / grey cloud in Cloudflare)"
  0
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

# tools/acme-pebble/fixtures.rb
#
# frozen_string_literal: true

# The app side of bin/acme-pebble: registers the custom domains the
# scenarios issue for, and reads back what the app recorded about their
# certificates. run.sh calls it with the same environment as the ACME
# endpoint it started, so both read the same datastore.
#
#   ruby tools/acme-pebble/fixtures.rb check-config        the run's datastore, before anything boots
#   ruby tools/acme-pebble/fixtures.rb ready NAME...       registered, TXT verified and resolving
#   ruby tools/acme-pebble/fixtures.rb unverified NAME...  registered, ownership not verified
#   ruby tools/acme-pebble/fixtures.rb state NAME          one line of JSON (below)
#   ruby tools/acme-pebble/fixtures.rb await NAME obtained
#   ruby tools/acme-pebble/fixtures.rb await NAME failed REASON
#   ruby tools/acme-pebble/fixtures.rb await NAME untouched
#
# await polls state until it matches, for ACME_PEBBLE_AWAIT seconds
# (default 30): Caddy delivers events in the background, after the
# handshake has already answered. It prints the last state and exits 0 on a
# match, 1 otherwise. obtained: a success recorded and no failure showing.
# failed REASON: a failure showing with that reason category. untouched:
# nothing recorded at all, checked once after waiting ACME_PEBBLE_SETTLE
# seconds (default 5), since only the absence of events is being tested.
#
# state prints {"domain":, "registered":, "allowed":, "failure":,
# "obtained_at":}. failure is CustomDomain#certificate_issuance_failure with
# detail, the colonel view (reason, failures, renewal, error, issuers), or
# null. obtained_at is the raw epoch ms of the last cert_obtained, or null.
#
# Records are made through the app's own write paths
# (Organization.create!, CustomDomain.create!), and verification is set
# the way a passing TXT check leaves it: ownership_verified and resolving.
#
# Run against the throwaway datastore run.sh starts, and nothing else.
# Every command first resolves the configuration the way boot does, without
# connecting, and refuses unless redis.uri is REDIS_URL exactly: a literal
# redis.uri in the checkout's etc/config.yaml wins over the environment.
# check-config does only that, and run.sh runs it before it starts the app.
# The other commands then boot and, before reading or writing, refuse unless
# the server that answers is the one run.sh started (INFO's process_id is
# ACME_PEBBLE_VALKEY_PID).

require 'json'

ONETIME_HOME = File.expand_path('../..', __dir__)
$LOAD_PATH.unshift(File.join(ONETIME_HOME, 'lib'))
Dir.chdir(ONETIME_HOME)

require 'onetime'

def redact(uri)
  Onetime::Utils.redact_uri_userinfo(uri)
end

# The configuration as boot resolves it (Onetime.boot! runs the same three
# steps), without connecting to anything.
def check_config
  expected = ENV.fetch('REDIS_URL') { abort 'fixtures.rb: REDIS_URL is not set (run through bin/acme-pebble)' }
  Onetime::Config.before_load
  conf     = Onetime::Config.after_load(Onetime::Config.load)
  uri      = conf.dig('redis', 'uri').to_s.strip.gsub(/\A["']|["']\z/, '')
  problems = []
  if uri != expected
    problems << "redis.uri resolves to #{redact(uri)}, not this run's datastore #{redact(expected)}"
  end
  problems << 'jobs.enabled is true, so the app would publish jobs to RabbitMQ' if conf.dig('jobs', 'enabled')
  return if problems.empty?

  abort <<~MSG
    fixtures.rb: refusing to run against this configuration (#{Onetime::Config.path}):
      #{problems.join("\n  ")}
    The checkout's etc/*.yaml win over the environment bin/acme-pebble sets.
    Run it from a clean checkout, for example:
      git worktree add ../ots-acme-pebble HEAD && ../ots-acme-pebble/bin/acme-pebble ...
  MSG
end

# After boot, before the first read or write: the server that answers must
# be the redis-server run.sh started.
def check_datastore
  expected = ENV.fetch('ACME_PEBBLE_VALKEY_PID') do
    abort 'fixtures.rb: ACME_PEBBLE_VALKEY_PID is not set (run through bin/acme-pebble)'
  end
  answered = Familia.dbclient.info('server')['process_id'].to_s
  return if answered == expected

  abort "fixtures.rb: the datastore at #{redact(Familia.uri.to_s)} is process #{answered}, " \
        "not the one bin/acme-pebble started (#{expected})"
end

COMMAND, *NAMES = ARGV
check_config
exit 0 if COMMAND == 'check-config'

Onetime.boot! :cli
check_datastore
require File.join(ONETIME_HOME, 'apps', 'internal', 'acme', 'application')

def register(name, verified:)
  existing = Onetime::CustomDomain.load_by_display_domain(name)
  abort "#{name} is already registered: the datastore is not a fresh one" if existing

  email = "owner@#{name}"
  owner = Onetime::Customer.new(email: email)
  owner.save
  org    = Onetime::Organization.create!("acme-pebble #{name}", owner, email)
  domain = Onetime::CustomDomain.create!(name, org.objid)
  if verified
    domain.ownership_verified = true
    domain.resolving          = true
    domain.save
  end
  warn "registered #{name} (#{verified ? 'ready' : 'unverified'}): " \
       "ready?=#{domain.ready?} serving_authorized?=#{domain.serving_authorized?}"
end

def state(name)
  puts JSON.generate(read_state(name))
end

def read_state(name)
  domain = Onetime::CustomDomain.load_by_display_domain(name)
  data   = {
    domain: name,
    registered: !domain.nil?,
    allowed: Internal::ACME::Application.domain_allowed?(name),
    failure: nil,
    obtained_at: nil,
  }
  if domain
    data[:failure] = domain.certificate_issuance_failure(detail: true)
    key            = domain.certificate_issuance
    obtained       = key.dbclient.hget(key.dbkey, 'obtained_at')
    data[:obtained_at] = obtained&.to_i
  end
  data
end

def matches?(data, expect, reason)
  failure = data[:failure]
  case expect
  when 'obtained' then failure.nil? && !data[:obtained_at].nil?
  when 'failed' then !failure.nil? && failure[:reason] == reason
  when 'untouched' then failure.nil? && data[:obtained_at].nil?
  else abort "unknown expectation #{expect.inspect}"
  end
end

def await(name, expect, reason = nil)
  abort 'await NAME failed needs a REASON' if expect == 'failed' && reason.to_s.empty?
  if expect == 'untouched'
    sleep Float(ENV.fetch('ACME_PEBBLE_SETTLE', '5'))
    data = read_state(name)
    puts JSON.generate(data)
    exit(matches?(data, expect, reason) ? 0 : 1)
  end

  deadline = Time.now + Float(ENV.fetch('ACME_PEBBLE_AWAIT', '30'))
  loop do
    data = read_state(name)
    if matches?(data, expect, reason)
      puts JSON.generate(data)
      exit 0
    end
    if Time.now > deadline
      puts JSON.generate(data)
      exit 1
    end
    sleep 0.5
  end
end

names = NAMES
abort 'usage: fixtures.rb check-config | ready|unverified|state|await NAME...' if names.empty?

case COMMAND
when 'ready' then names.each { |name| register(name, verified: true) }
when 'unverified' then names.each { |name| register(name, verified: false) }
when 'state' then names.each { |name| state(name) }
when 'await' then await(*names.first(3))
else abort "unknown command #{COMMAND.inspect}"
end

# try/unit/security/verification_email_window_try.rb
#
# frozen_string_literal: true

# VerificationEmailWindow: at most one verification email per address per
# window, as a never-released Familia::Lock whose Redis expiry ends the
# window. Runs against the REAL test datastore.
#
# We test:
# 1. First claim for an address succeeds, every later claim in the window fails
# 2. Case and surrounding whitespace do not open a second window
# 3. A different address is independent
# 4. The key carries the window as its TTL, and no plaintext address
# 5. Blank addresses never claim
# 6. reset! ends the window, after which the address can claim again
# 7. A custom window length sets the TTL
# 8. The window comes from site.authentication.unverified_signups
#    .verification_email_window; a missing or non-positive value is one hour
#
# RUN (always via the lane runner — see AGENTS.md):
#   tests/lanes/run unit --only try/unit/security/verification_email_window_try.rb

require_relative '../../support/test_models'
require 'onetime/security/verification_email_window'

OT.boot! :test, true

@window = Onetime::Security::VerificationEmailWindow
@redis  = Familia.dbclient
@run    = SecureRandom.hex(6)
@addr   = "window-#{@run}@example.com"
@other  = "window-other-#{@run}@example.com"
@short  = "window-short-#{@run}@example.com"
@confd  = "window-config-#{@run}@example.com"

# Tryout files share one process and OT.conf is global; snapshot the booted
# config so the teardown can restore it for later files.
@saved_conf = YAML.load(YAML.dump(OT.conf))

def set_verification_email_window(value)
  new_conf = YAML.load(YAML.dump(@saved_conf))
  new_conf['site'] ||= {}
  new_conf['site']['authentication'] ||= {}
  new_conf['site']['authentication']['unverified_signups'] = { 'verification_email_window' => value }
  OT.send(:conf=, new_conf)
end

## first verification email to an address claims the window
@window.claim?(@addr)
#=> true

## a second one in the window is refused
@window.claim?(@addr)
#=> false

## a refusal does not reset anything: a third is refused too
@window.claim?(@addr)
#=> false

## the same address in another case and with spaces shares the window
@window.claim?("  #{@addr.upcase} ")
#=> false

## a different address has its own window
@window.claim?(@other)
#=> true

## the key's TTL is the window (allow a couple of seconds of wall clock)
@redis.ttl(@window.key_for(@addr)).between?(@window::WINDOW - 5, @window::WINDOW)
#=> true

## key shape: fixed prefix + 64 hex chars, no part of the address in it
key = @window.key_for(@addr)
[key.match?(/\Averification_email:window:\h{64}\z/), key.include?(@run)]
#=> [true, false]

## blank and nil addresses never claim and have no key
[@window.claim?(nil), @window.claim?('   '), @window.key_for(nil)]
#=> [false, false, nil]

## reset! ends an open window
@window.reset!(@addr)
#=> true

## after reset! the address can claim again
@window.claim?(@addr)
#=> true

## reset! on an address with no open window reports false
@window.reset!("window-none-#{@run}@example.com")
#=> false

## a custom window length sets the TTL
@window.claim?(@short, window: 30)
@redis.ttl(@window.key_for(@short)).between?(25, 30)
#=> true

## the configured window replaces the one-hour default
set_verification_email_window(7200)
@window.configured_window
#=> 7200

## claim? uses the configured window as the TTL
@window.claim?(@confd)
@redis.ttl(@window.key_for(@confd)).between?(7195, 7200)
#=> true

## a zero window falls back to one hour instead of turning the gate off
set_verification_email_window(0)
@window.configured_window
#=> 3600

## a value that is not a number falls back to one hour
set_verification_email_window('soon')
@window.configured_window
#=> 3600

## a missing setting is one hour
set_verification_email_window(nil)
@window.configured_window
#=> 3600

OT.send(:conf=, @saved_conf)
@window.reset!(@addr)
@window.reset!(@other)
@window.reset!(@short)
@window.reset!(@confd)

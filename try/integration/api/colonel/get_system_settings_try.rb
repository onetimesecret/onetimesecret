# try/integration/api/colonel/get_system_settings_try.rb
#
# frozen_string_literal: true

# Integration tests for the colonel system-settings endpoint credential masking
# (ITEM 11 — no-creds-in-payload):
#
#   GET /api/colonel/config
#
# The emailer section carries SMTP user/pass; the mail (TrueMail) section can
# carry a verification-API key. Both must be masked (last-4 visible) before they
# cross the wire, while non-secret config (host / port / from / verifier_email)
# stays visible. Covers:
# - emailer.user / emailer.pass masked (not cleartext), host/port/from visible
# - mail.verifier_api_key masked, verifier_email / smtp_secure visible
# - features.domains.approximated.api_key masked, the incoming default
#   passphrase masked whole, non-secret feature settings visible
# - 403 non-colonel, 401 anonymous
#
# Run: try --agent try/integration/api/colonel/get_system_settings_try.rb

require 'rack/test'
require_relative '../../../support/test_helpers'

OT.boot! :test

require 'onetime/application/registry'
Onetime::Application::Registry.prepare_application_registry

@test = Object.new
@test.extend Rack::Test::Methods

def @test.app
  Onetime::Application::Registry.generate_rack_url_map
end

def get(*args);    @test.get(*args);    end
def last_response; @test.last_response; end

@timestamp = Familia.now.to_i

@colonel = Onetime::Customer.create!(email: "colonel_gss_#{@timestamp}@example.com")
@colonel.role = 'colonel'
@colonel.verified = 'true'
@colonel.verified_by = 'email'
@colonel.save

@regular = Onetime::Customer.create!(email: "regular_gss_#{@timestamp}@example.com")
@regular.verified = 'true'
@regular.verified_by = 'email'
@regular.save

@colonel_session = {
  'authenticated' => true, 'external_id' => @colonel.extid, 'email' => @colonel.email,
}
@regular_session = {
  'authenticated' => true, 'external_id' => @regular.extid, 'email' => @regular.email,
}

def colonel_headers
  { 'rack.session' => @colonel_session, 'HTTP_ACCEPT' => 'application/json' }
end

# Inject known secret-bearing config (test-mode conf is NOT deep-frozen). Saved
# and restored at teardown so this file does not leak state into the process.
@orig_emailer = OT.conf.get('emailer')
@orig_mail    = OT.conf.get('mail')

OT.conf['emailer'] = {
  'mode' => 'smtp',
  'host' => 'smtp.example.com',
  'port' => 587,
  'from' => 'noreply@example.com',
  'user' => 'smtp-user-abcd',
  'pass' => 'super-secret-password',
}
OT.conf['mail'] = {
  'verifier_email' => 'verify@example.com',
  'smtp_secure'    => true,
  'verifier_api_key' => 'truemail-api-key-wxyz',
}

# The diagnostics section echoes the Redis URI; password and query must be masked
# while the username stays visible.
@orig_redis      = OT.conf.get('redis')
OT.conf['redis'] = (@orig_redis || {}).merge(
  'uri' => 'redis://ops:pa/ss@cache.example.com:6379/0?password=query-secret',
)

# The features section carries two credentials (the Approximated API key and
# the incoming default passphrase) next to settings that are not secret. The
# passphrase is short on purpose: a mask that keeps the last 4 characters
# would show most of it.
@orig_features = OT.conf.get('features', nil)
@features      = @orig_features || {}
@domains       = @features['domains'] || {}

OT.conf['features'] = @features.merge(
  'regions' => (@features['regions'] || {}).merge(
    'jurisdictions' => [
      {
        'identifier' => 'EU',
        'domain' => 'eu.example.com',
        'display_name_i18n_key' => 'web.regions.jurisdictions.eu.name',
      },
    ],
  ),
  'incoming' => (@features['incoming'] || {}).merge('default_passphrase' => 'teapot'),
  'domains' => @domains.merge(
    'approximated' => (@domains['approximated'] || {}).merge(
      'api_key' => 'approx-live-key-0123456789wxyz',
      'proxy_host' => 'proxy.example.com',
    ),
  ),
)

URL = '/api/colonel/config'

# ----------------------------------------------------------------
# Authorization
# ----------------------------------------------------------------

## Non-colonel gets 403
get URL, {}, { 'rack.session' => @regular_session, 'HTTP_ACCEPT' => 'application/json' }
last_response.status
#=> 403

## Anonymous gets 401
@test.clear_cookies
get URL, {}, { 'HTTP_ACCEPT' => 'application/json' }
last_response.status
#=> 401

# ----------------------------------------------------------------
# Emailer masking
# ----------------------------------------------------------------

## 200 with an emailer section
get URL, {}, colonel_headers
@resp = JSON.parse(last_response.body)
[last_response.status, @resp['details'].key?('emailer')]
#=> [200, true]

## The sections are the OT.conf ones; logging and billing are separate config objects
@resp = JSON.parse(last_response.body)
@resp['details'].keys.sort
#=> ['authentication', 'diagnostics', 'emailer', 'features', 'interface', 'mail', 'secret_options']

## emailer.user is masked (not cleartext) but keeps its last 4 chars
@resp = JSON.parse(last_response.body)
u = @resp['details']['emailer']['user']
[u != 'smtp-user-abcd', u.include?('*'), u.end_with?('abcd')]
#=> [true, true, true]

## emailer.pass is masked (no cleartext secret on the wire)
@resp = JSON.parse(last_response.body)
p = @resp['details']['emailer']['pass']
[p != 'super-secret-password', p.include?('*')]
#=> [true, true]

## non-secret emailer config stays visible (host / port / from)
@resp = JSON.parse(last_response.body)
e = @resp['details']['emailer']
[e['host'], e['port'], e['from']]
#=> ['smtp.example.com', 587, 'noreply@example.com']

# ----------------------------------------------------------------
# Mail (TrueMail) masking
# ----------------------------------------------------------------

## mail.verifier_api_key is masked, keeping last 4
@resp = JSON.parse(last_response.body)
k = @resp['details']['mail']['verifier_api_key']
[k != 'truemail-api-key-wxyz', k.include?('*'), k.end_with?('wxyz')]
#=> [true, true, true]

## non-secret mail config stays visible (verifier_email / smtp_secure)
@resp = JSON.parse(last_response.body)
m = @resp['details']['mail']
[m['verifier_email'], m['smtp_secure']]
#=> ['verify@example.com', true]

# ----------------------------------------------------------------
# Diagnostics redis_uri masking
# ----------------------------------------------------------------

## diagnostics.redis_uri keeps the username, masks the password and the query
@resp = JSON.parse(last_response.body)
@resp['details']['diagnostics']['redis_uri']
#=> 'redis://ops:****@cache.example.com:6379/0?****'

# ----------------------------------------------------------------
# Features masking
# ----------------------------------------------------------------

## features.domains.approximated.api_key is masked, keeping last 4
@resp = JSON.parse(last_response.body)
k = @resp['details']['features']['domains']['approximated']['api_key']
[k != 'approx-live-key-0123456789wxyz', k.include?('*'), k.end_with?('wxyz')]
#=> [true, true, true]

## features.incoming.default_passphrase is masked whole, with no visible tail
@resp = JSON.parse(last_response.body)
@resp['details']['features']['incoming']['default_passphrase']
#=> '****'

## neither feature credential is anywhere in the response body
[last_response.body.include?('approx-live-key-0123456789wxyz'), last_response.body.include?('teapot')]
#=> [false, false]

## non-secret feature settings stay visible (host / strategy / limit)
@resp = JSON.parse(last_response.body)
f = @resp['details']['features']
[
  f['domains']['approximated']['proxy_host'],
  f['domains']['validation_strategy'] == OT.conf.get('features.domains.validation_strategy'),
  f['incoming']['memo_max_length'] == OT.conf.get('features.incoming.memo_max_length'),
]
#=> ['proxy.example.com', true, true]

## a flag and a section whose names match the secret pattern stay visible
@resp = JSON.parse(last_response.body)
f = @resp['details']['features']
[
  f['organizations']['incoming_secrets_enabled'] == OT.conf.get('features.organizations.incoming_secrets_enabled'),
  f['secret_activity'].is_a?(Hash),
  f['secret_activity'] == OT.conf.get('features.secret_activity'),
]
#=> [true, true, true]

## a translation lookup key is not a credential and stays visible
@resp = JSON.parse(last_response.body)
@resp['details']['features']['regions']['jurisdictions'].first['display_name_i18n_key']
#=> 'web.regions.jurisdictions.eu.name'

## the live configuration keeps the clear values (the response is a masked copy)
[OT.conf.get('features.domains.approximated.api_key'), OT.conf.get('features.incoming.default_passphrase')]
#=> ['approx-live-key-0123456789wxyz', 'teapot']

## an all-digit passphrase (an Integer once YAML reads it) is masked whole
OT.conf['features'] = OT.conf.get('features').merge(
  'incoming' => OT.conf.get('features.incoming').merge('default_passphrase' => 482_913),
)
get URL, {}, colonel_headers
[last_response.status, JSON.parse(last_response.body)['details']['features']['incoming']['default_passphrase']]
#=> [200, '****']

## a passphrase that YAML reads as a Date, a Symbol or a Boolean is masked whole
[Date.new(2026, 1, 2), :teapot, true, false].map do |typed|
  OT.conf['features'] = OT.conf.get('features').merge(
    'incoming' => OT.conf.get('features.incoming').merge('default_passphrase' => typed),
  )
  get URL, {}, colonel_headers
  [last_response.status, JSON.parse(last_response.body)['details']['features']['incoming']['default_passphrase']]
end
#=> [[200, '****'], [200, '****'], [200, '****'], [200, '****']]

## an all-digit API key (an Integer once YAML reads it) is masked, keeping last 4
OT.conf['features'] = OT.conf.get('features').merge(
  'domains' => OT.conf.get('features.domains').merge(
    'approximated' => OT.conf.get('features.domains.approximated').merge('api_key' => 4_815_162_342),
  ),
)
get URL, {}, colonel_headers
k = JSON.parse(last_response.body)['details']['features']['domains']['approximated']['api_key']
[last_response.status, k, last_response.body.include?('4815162342')]
#=> [200, '******2342', false]

## a passphrase in brackets or braces (an Array or a Hash once YAML reads it) is masked whole
[['Tr0ub4dor'], { 'Tr0ub4dor' => nil }].map do |typed|
  OT.conf['features'] = OT.conf.get('features').merge(
    'incoming' => OT.conf.get('features.incoming').merge('default_passphrase' => typed),
  )
  get URL, {}, colonel_headers
  [JSON.parse(last_response.body)['details']['features']['incoming']['default_passphrase'], last_response.body.include?('Tr0ub4dor')]
end
#=> [['****', false], ['****', false]]

## each API key in a list is masked, keeping last 4
OT.conf['features'] = OT.conf.get('features').merge(
  'domains' => OT.conf.get('features.domains').merge(
    'approximated' => OT.conf.get('features.domains.approximated').merge('api_key' => %w[live-key-0001 live-key-0002]),
  ),
)
get URL, {}, colonel_headers
[JSON.parse(last_response.body)['details']['features']['domains']['approximated']['api_key'], last_response.body.include?('live-key')]
#=> [['*********0001', '*********0002'], false]

## an unset passphrase stays unset, so the reader can tell it from a set one
OT.conf['features'] = OT.conf.get('features').merge(
  'incoming' => OT.conf.get('features.incoming').merge('default_passphrase' => nil),
)
get URL, {}, colonel_headers
[last_response.status, JSON.parse(last_response.body)['details']['features']['incoming']['default_passphrase']]
#=> [200, nil]

# ----------------------------------------------------------------
# Teardown
# ----------------------------------------------------------------
OT.conf['emailer']  = @orig_emailer
OT.conf['mail']     = @orig_mail
OT.conf['redis']    = @orig_redis
OT.conf['features'] = @orig_features
@colonel.destroy!  rescue nil
@regular.destroy!  rescue nil

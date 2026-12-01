# try/unit/mail/provider_credentials_contract_try.rb
#
# frozen_string_literal: true

# Tests for the credential key contract between Mailer.build_provider_config
# and sender strategy consumers.
#
# Background: build_provider_config previously returned symbol keys (:team_token,
# :api_token, etc.) but strategy consumers accessed them with string keys
# ('team_token'). This mismatch caused provider verification to always fail
# because credentials['team_token'] was nil when the hash had :team_token.
#
# Convention: anything crossing an interface boundary uses string keys.
#
# Validates:
# 1. build_provider_config returns string keys for ALL providers
# 2. Lettermint credentials include team_token and api_token as string keys
# 3. SES credentials include region, access_key_id, secret_access_key as string keys
# 4. SendGrid credentials include api_key as string key
# 5. SMTP credentials include host, port, username, password as string keys
# 6. provider_credentials (public API) returns string keys
# 7. Strategy consumers can access credentials with string keys
# 8. No symbol keys leak into credential hashes

require_relative '../../support/test_helpers'
require 'climate_control'

# Load the app
OT.boot! :test, false

# Load the mail module
require 'onetime/mail'

# Swap in an emailer section with values for all providers so
# build_provider_config can resolve credentials without hitting real
# environment variables, and clear email_providers. The teardown puts the
# suite's sections back.
@saved_emailer         = OT.conf.get('emailer')
@saved_email_providers = OT.conf.get('email_providers', nil)
OT.conf['emailer'] = {
  'mode' => 'logger',
  'from' => 'test@example.com',
  # SMTP
  'host' => 'smtp.example.com',
  'port' => 587,
  'user' => 'smtp_user',
  'pass' => 'smtp_pass',
  'auth' => 'login',
  'domain' => 'example.com',
  'tls' => true,
  'allow_unauthenticated_fallback' => true,
  # SES
  'region' => 'us-east-1',
  # SendGrid
  'sendgrid_api_key' => 'SG.test-key',
  # Lettermint
  'lettermint_api_token' => 'lm-sending-token',
  'lettermint_team_token' => 'lm-team-token',
  'lettermint_base_url' => 'https://api.lettermint.co/v1',
  'lettermint_timeout' => 30,
  # SMTP2GO
  'smtp2go_api_key' => 'api-contract-test-key',
  'smtp2go_timeout' => 30,
}
OT.conf['email_providers'] = {}

# --- SMTP: string keys only ---

## SMTP config returns a Hash
@smtp_config = Onetime::Mail::Mailer.send(:build_provider_config, 'smtp')
@smtp_config.is_a?(Hash)
#=> true

## SMTP config has string key 'host'
@smtp_config.key?('host')
#=> true

## SMTP config has string key 'port'
@smtp_config.key?('port')
#=> true

## SMTP config has string key 'username'
@smtp_config.key?('username')
#=> true

## SMTP config has string key 'password'
@smtp_config.key?('password')
#=> true

## SMTP config has string key 'domain'
@smtp_config.key?('domain')
#=> true

## SMTP config has string key 'tls'
@smtp_config.key?('tls')
#=> true

## SMTP config forwards 'allow_unauthenticated_fallback' from emailer config
@smtp_config.key?('allow_unauthenticated_fallback') && @smtp_config['allow_unauthenticated_fallback'] == true
#=> true

## SMTP config forwards 'auth' from emailer config (#4889)
@smtp_config['auth']
#=> 'login'

## SMTP config contains NO symbol keys
@smtp_config.keys.none? { |k| k.is_a?(Symbol) }
#=> true

## SMTP host value is correct
@smtp_config['host']
#=> 'smtp.example.com'

# --- SES: string keys only ---

## SES config returns a Hash
@ses_config = Onetime::Mail::Mailer.send(:build_provider_config, 'ses')
@ses_config.is_a?(Hash)
#=> true

## SES config has string key 'region'
@ses_config.key?('region')
#=> true

## SES config has string key 'access_key_id'
@ses_config.key?('access_key_id')
#=> true

## SES config has string key 'secret_access_key'
@ses_config.key?('secret_access_key')
#=> true

## SES config contains NO symbol keys
@ses_config.keys.none? { |k| k.is_a?(Symbol) }
#=> true

## SES region value is correct
@ses_config['region']
#=> 'us-east-1'

# --- SendGrid: string keys only ---

## SendGrid config returns a Hash
@sg_config = Onetime::Mail::Mailer.send(:build_provider_config, 'sendgrid')
@sg_config.is_a?(Hash)
#=> true

## SendGrid config has string key 'api_key'
@sg_config.key?('api_key')
#=> true

## SendGrid config contains NO symbol keys
@sg_config.keys.none? { |k| k.is_a?(Symbol) }
#=> true

## SendGrid api_key value is correct
@sg_config['api_key']
#=> 'SG.test-key'

# --- Lettermint: string keys only ---

## Lettermint config returns a Hash
@lm_config = Onetime::Mail::Mailer.send(:build_provider_config, 'lettermint')
@lm_config.is_a?(Hash)
#=> true

## Lettermint config has string key 'api_token'
@lm_config.key?('api_token')
#=> true

## Lettermint config has string key 'team_token'
@lm_config.key?('team_token')
#=> true

## Lettermint config has string key 'base_url'
@lm_config.key?('base_url')
#=> true

## Lettermint config has string key 'timeout'
@lm_config.key?('timeout')
#=> true

## Lettermint config contains NO symbol keys
@lm_config.keys.none? { |k| k.is_a?(Symbol) }
#=> true

## Lettermint team_token value is correct
@lm_config['team_token']
#=> 'lm-team-token'

## Lettermint api_token value is correct
@lm_config['api_token']
#=> 'lm-sending-token'

# --- SMTP2GO: string keys only ---

## SMTP2GO config returns a Hash
@s2g_config = Onetime::Mail::Mailer.send(:build_provider_config, 'smtp2go')
@s2g_config.is_a?(Hash)
#=> true

## SMTP2GO config has string key 'api_key'
@s2g_config.key?('api_key')
#=> true

## SMTP2GO config has string key 'returnpath_subdomain'
@s2g_config.key?('returnpath_subdomain')
#=> true

## SMTP2GO config has string key 'tracking_subdomain'
@s2g_config.key?('tracking_subdomain')
#=> true

## SMTP2GO config has string key 'timeout'
@s2g_config.key?('timeout')
#=> true

## SMTP2GO config contains NO symbol keys
@s2g_config.keys.none? { |k| k.is_a?(Symbol) }
#=> true

## SMTP2GO api_key value is correct
@s2g_config['api_key']
#=> 'api-contract-test-key'

## SMTP2GO returnpath_subdomain defaults to bounce
@s2g_config['returnpath_subdomain']
#=> 'bounce'

## SMTP2GO tracking_subdomain defaults to track
@s2g_config['tracking_subdomain']
#=> 'track'

# --- Mailkube: string keys only ---

## Mailkube config returns a Hash
@mk_config = ClimateControl.modify(MAILKUBE_API_KEY: 'mk_contract-test-key') do
  Onetime::Mail::Mailer.send(:build_provider_config, 'mailkube')
end
@mk_config.is_a?(Hash)
#=> true

## Mailkube config contains NO symbol keys
@mk_config.keys.none? { |k| k.is_a?(Symbol) }
#=> true

## Mailkube api_key comes from its dedicated environment variable
@mk_config['api_key']
#=> 'mk_contract-test-key'

# --- Logger: empty hash ---

## Logger config returns empty hash
@logger_config = Onetime::Mail::Mailer.send(:build_provider_config, 'logger')
@logger_config
#=> {}

# --- Unknown provider: empty hash ---

## Unknown provider returns empty hash
@unknown_config = Onetime::Mail::Mailer.send(:build_provider_config, 'unknown_provider')
@unknown_config
#=> {}

# --- Public API: provider_credentials returns string keys ---

## provider_credentials for lettermint returns string keys
@public_lm = Onetime::Mail::Mailer.provider_credentials('lettermint')
@public_lm.key?('team_token') && @public_lm.key?('api_token')
#=> true

## provider_credentials for ses returns string keys
@public_ses = Onetime::Mail::Mailer.provider_credentials('ses')
@public_ses.key?('region')
#=> true

## provider_credentials for sendgrid returns string keys
@public_sg = Onetime::Mail::Mailer.provider_credentials('sendgrid')
@public_sg.key?('api_key')
#=> true

## provider_credentials for smtp2go returns string keys
@public_s2g = Onetime::Mail::Mailer.provider_credentials('smtp2go')
@public_s2g.key?('api_key') && @public_s2g.key?('returnpath_subdomain')
#=> true

## provider_credentials for mailkube returns string keys
@public_mk = ClimateControl.modify(MAILKUBE_API_KEY: 'mk_contract-test-key') do
  Onetime::Mail::Mailer.provider_credentials('mailkube')
end
@public_mk.key?('api_key')
#=> true

# --- Contract: strategy consumers can use string key access ---

## Lettermint credentials team_token accessible via string key (the bug scenario)
creds = Onetime::Mail::Mailer.provider_credentials('lettermint')
creds['team_token'].nil? == false
#=> true

## Lettermint credentials team_token is the expected value
creds = Onetime::Mail::Mailer.provider_credentials('lettermint')
creds['team_token']
#=> 'lm-team-token'

## Lettermint credentials api_token accessible via string key
creds = Onetime::Mail::Mailer.provider_credentials('lettermint')
creds['api_token']
#=> 'lm-sending-token'

## SES credentials region accessible via string key
creds = Onetime::Mail::Mailer.provider_credentials('ses')
creds['region']
#=> 'us-east-1'

## SendGrid credentials api_key accessible via string key
creds = Onetime::Mail::Mailer.provider_credentials('sendgrid')
creds['api_key']
#=> 'SG.test-key'

## SMTP2GO credentials api_key accessible via string key
creds = Onetime::Mail::Mailer.provider_credentials('smtp2go')
creds['api_key']
#=> 'api-contract-test-key'

# --- SES provisioning region is decoupled from EMAILER_REGION ---
# provider_credentials('ses') sources region from email_providers.ses
# (CUSTOM_MAIL_SES_REGION), independent of emailer.region (EMAILER_REGION),
# so an install can run SMTP transactional mail and SES sender provisioning
# in different regions.

## SES provisioning region comes from email_providers.ses, overriding emailer.region
OT.conf['email_providers'] = { 'ses' => { 'region' => 'eu-west-1' } }
Onetime::Mail::Mailer.provider_credentials('ses')['region']
#=> 'eu-west-1'

## Delivery path (build_provider_config) still uses emailer.region, unaffected
Onetime::Mail::Mailer.send(:build_provider_config, 'ses')['region']
#=> 'us-east-1'

## Clear email_providers again for any later cases
OT.conf['email_providers'] = {}
Onetime::Mail::Mailer.provider_credentials('ses')['region']
#=> 'us-east-1'

# --- SES provisioning credentials are decoupled from emailer.user/pass (SMTP_*) ---
# build_provider_config('ses') resolves access_key_id/secret_access_key from
# emailer.user/pass (i.e. SMTP_USERNAME/SMTP_PASSWORD when EMAILER_MODE=smtp).
# email_providers.ses.{access_key_id,secret_access_key} (CUSTOM_MAIL_SES_* /
# AWS_*) must override them so the SMTP login never leaks into the SES client.

## Delivery-path config exposes the emailer-derived (SMTP) key pair
@delivery_ses = Onetime::Mail::Mailer.send(:build_provider_config, 'ses')
[@delivery_ses['access_key_id'], @delivery_ses['secret_access_key']]
#=> ['smtp_user', 'smtp_pass']

## provider_credentials('ses') overrides the key pair from email_providers.ses
OT.conf['email_providers'] = { 'ses' => { 'access_key_id' => 'AKIA_SES', 'secret_access_key' => 'ses-secret' } }
@ses_api_creds = Onetime::Mail::Mailer.provider_credentials('ses')
[@ses_api_creds['access_key_id'], @ses_api_creds['secret_access_key']]
#=> ['AKIA_SES', 'ses-secret']

## With no email_providers.ses creds, it falls back to emailer.user/pass
OT.conf['email_providers'] = {}
@fallback_creds = Onetime::Mail::Mailer.provider_credentials('ses')
[@fallback_creds['access_key_id'], @fallback_creds['secret_access_key']]
#=> ['smtp_user', 'smtp_pass']

# --- SMTP2GO: absent api_key signals no-credentials with an empty hash ---
# DomainValidationWorker and its boot check_essentials! guard on
# `creds && !creds.empty?`. The bounce/track subdomain and base_url defaults
# must NOT survive .compact when the api_key is absent, or the
# skip-provider-check degraded mode is unreachable and a rotated key silently
# flips verified domains to failed.

## Without an api_key anywhere (emailer, email_providers, ENV), smtp2go credentials are empty
OT.conf['emailer'] = { 'mode' => 'smtp2go', 'from' => 'test@example.com' }
# Restore ENV inside the same testcase (ensure), so a failure here can't
# leak a mutated ENV into the rest of the shared tryouts process.
saved_s2g_env = ENV.delete('SMTP2GO_API_KEY')
begin
  Onetime::Mail::Mailer.provider_credentials('smtp2go')
ensure
  ENV['SMTP2GO_API_KEY'] = saved_s2g_env if saved_s2g_env
end
#=> {}

## An api_key from the email_providers YAML source restores the full config with subdomain defaults
OT.conf['email_providers'] = { 'smtp2go' => { 'api_key' => 'api-from-yaml' } }
creds = Onetime::Mail::Mailer.provider_credentials('smtp2go')
[creds['api_key'], creds['returnpath_subdomain'], creds['tracking_subdomain']]
#=> ['api-from-yaml', 'bounce', 'track']

## An api_key from ENV alone also restores the full config
OT.conf['email_providers'] = {}
saved_s2g_env = ENV['SMTP2GO_API_KEY']
begin
  ENV['SMTP2GO_API_KEY'] = 'api-from-env'
  creds = Onetime::Mail::Mailer.provider_credentials('smtp2go')
ensure
  if saved_s2g_env
    ENV['SMTP2GO_API_KEY'] = saved_s2g_env
  else
    ENV.delete('SMTP2GO_API_KEY')
  end
end
creds['api_key']
#=> 'api-from-env'

# --- Mailkube: absent api_key signals no-credentials with an empty hash ---

## Without an api_key, mailkube credentials are empty even with MAILKUBE_USER_AGENT_SUFFIX set
OT.conf['emailer'] = { 'mode' => 'mailkube', 'from' => 'test@example.com' }
saved_mk_env = %w[MAILKUBE_API_KEY MAILKUBE_USER_AGENT_SUFFIX].to_h { |key| [key, ENV.delete(key)] }
begin
  ENV['MAILKUBE_USER_AGENT_SUFFIX'] = 'acme-ots/2.0'
  Onetime::Mail::Mailer.provider_credentials('mailkube')
ensure
  saved_mk_env.each { |key, value| value.nil? ? ENV.delete(key) : (ENV[key] = value) }
end
#=> {}

# Teardown
OT.conf['emailer']         = @saved_emailer
OT.conf['email_providers'] = @saved_email_providers

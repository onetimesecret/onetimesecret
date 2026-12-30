# try/integration/email/mailer_backend_selection_try.rb
#
# frozen_string_literal: true

# Tests the backend selection logic in Mailer.
#
# The Mailer selects backend based on:
# 1. Explicit mode in config (takes precedence)
# 2. Auto-detection based on config/env vars
# 3. Fallback to logger when nothing else matches
#
# Note: This test forces EMAILER_MODE to avoid using production backends.

require_relative '../../support/test_helpers'

# Force logger mode for safe testing
ENV['EMAILER_MODE'] = 'logger'

# Load the app
OT.boot! :test, false

# Load the mail module
require 'onetime/mail'

# Force config reload
Onetime::Config.load

# TRYOUTS

## Mailer has delivery_backend class method
Onetime::Mail::Mailer.respond_to?(:delivery_backend)
#=> true

## Mailer has reset! class method
Onetime::Mail::Mailer.respond_to?(:reset!)
#=> true

## Mailer has from_address class method
Onetime::Mail::Mailer.respond_to?(:from_address)
#=> true

## Mailer has from_name class method
Onetime::Mail::Mailer.respond_to?(:from_name)
#=> true

## With EMAILER_MODE=logger, backend is Logger
Onetime::Mail::Mailer.reset!
Onetime::Mail::Mailer.delivery_backend.class
#=> Onetime::Mail::Delivery::Logger

## Backend is cached after first access
Onetime::Mail::Mailer.reset!
backend1 = Onetime::Mail::Mailer.delivery_backend
backend2 = Onetime::Mail::Mailer.delivery_backend
backend1.object_id == backend2.object_id
#=> true

## reset! clears cached backend
Onetime::Mail::Mailer.reset!
backend1 = Onetime::Mail::Mailer.delivery_backend
Onetime::Mail::Mailer.reset!
backend2 = Onetime::Mail::Mailer.delivery_backend
backend1.object_id == backend2.object_id
#=> false

## from_address returns string
Onetime::Mail::Mailer.from_address.class
#=> String

## from_address is not empty
Onetime::Mail::Mailer.from_address.empty?
#=> false

## Unknown template raises ArgumentError
begin
  Onetime::Mail::Mailer.send(:template_class_for, :nonexistent)
rescue ArgumentError => e
  e.message
end
#=> 'Unknown template: nonexistent'

## template_class_for :secret_link returns SecretLink
Onetime::Mail::Mailer.send(:template_class_for, :secret_link)
#=> Onetime::Mail::Templates::SecretLink

## template_class_for :welcome returns Welcome
Onetime::Mail::Mailer.send(:template_class_for, :welcome)
#=> Onetime::Mail::Templates::Welcome

## template_class_for :password_request returns PasswordRequest
Onetime::Mail::Mailer.send(:template_class_for, :password_request)
#=> Onetime::Mail::Templates::PasswordRequest

## template_class_for :incoming_secret returns IncomingSecret
Onetime::Mail::Mailer.send(:template_class_for, :incoming_secret)
#=> Onetime::Mail::Templates::IncomingSecret

## template_class_for :new_login_alert returns NewLoginAlert
Onetime::Mail::Mailer.send(:template_class_for, :new_login_alert)
#=> Onetime::Mail::Templates::NewLoginAlert

## template_class_for :mfa_enabled returns MfaEnabled
Onetime::Mail::Mailer.send(:template_class_for, :mfa_enabled)
#=> Onetime::Mail::Templates::MfaEnabled

## template_class_for :mfa_disabled returns MfaDisabled
Onetime::Mail::Mailer.send(:template_class_for, :mfa_disabled)
#=> Onetime::Mail::Templates::MfaDisabled

## template_class_for :sign_in_methods_removed returns SignInMethodsRemoved
Onetime::Mail::Mailer.send(:template_class_for, :sign_in_methods_removed)
#=> Onetime::Mail::Templates::SignInMethodsRemoved

## template_class_for :password_changed returns PasswordChanged
Onetime::Mail::Mailer.send(:template_class_for, :password_changed)
#=> Onetime::Mail::Templates::PasswordChanged

## template_class_for :role_changed returns RoleChanged
Onetime::Mail::Mailer.send(:template_class_for, :role_changed)
#=> Onetime::Mail::Templates::RoleChanged

## template_class_for :member_removed returns MemberRemoved
Onetime::Mail::Mailer.send(:template_class_for, :member_removed)
#=> Onetime::Mail::Templates::MemberRemoved

## template_class_for :organization_deleted returns OrganizationDeleted
Onetime::Mail::Mailer.send(:template_class_for, :organization_deleted)
#=> Onetime::Mail::Templates::OrganizationDeleted

# Billing templates: their view classes are only defined when billing is
# enabled, so template_class_for resolves them when billing is on and raises
# ArgumentError (not NameError) when billing is off. These checks pass in
# either configuration.

## template_class_for :trial_expiring resolves when billing enabled, else raises ArgumentError
if OT.billing_config.enabled?
  Onetime::Mail::Mailer.send(:template_class_for, :trial_expiring) == Onetime::Mail::Templates::TrialExpiring
else
  begin
    Onetime::Mail::Mailer.send(:template_class_for, :trial_expiring)
    false
  rescue ArgumentError
    true
  end
end
#=> true

## template_class_for :subscription_changed resolves when billing enabled, else raises ArgumentError
if OT.billing_config.enabled?
  Onetime::Mail::Mailer.send(:template_class_for, :subscription_changed) == Onetime::Mail::Templates::SubscriptionChanged
else
  begin
    Onetime::Mail::Mailer.send(:template_class_for, :subscription_changed)
    false
  rescue ArgumentError
    true
  end
end
#=> true

## build_provider_config for logger returns empty hash
config = Onetime::Mail::Mailer.send(:build_provider_config, 'logger')
config
#=> {}

## build_provider_config for smtp includes host key (string keys per interface convention)
config = Onetime::Mail::Mailer.send(:build_provider_config, 'smtp')
config.key?('host')
#=> true

## build_provider_config for ses includes region key (string keys per interface convention)
config = Onetime::Mail::Mailer.send(:build_provider_config, 'ses')
config.key?('region')
#=> true

## build_provider_config for sendgrid includes api_key key (string keys per interface convention)
config = Onetime::Mail::Mailer.send(:build_provider_config, 'sendgrid')
config.key?('api_key')
#=> true

## build_provider_config for mailkube includes api_key key (string keys per interface convention)
saved_mk_key = ENV['MAILKUBE_API_KEY']
begin
  ENV['MAILKUBE_API_KEY'] = 'mk_test-key'
  config = Onetime::Mail::Mailer.send(:build_provider_config, 'mailkube')
ensure
  saved_mk_key.nil? ? ENV.delete('MAILKUBE_API_KEY') : (ENV['MAILKUBE_API_KEY'] = saved_mk_key)
end
config.key?('api_key')
#=> true

## build_provider_config for mailkube without an api_key returns an empty hash
saved_mk_key = ENV.delete('MAILKUBE_API_KEY')
begin
  Onetime::Mail::Mailer.send(:build_provider_config, 'mailkube')
ensure
  ENV['MAILKUBE_API_KEY'] = saved_mk_key if saved_mk_key
end
#=> {}

## build_provider_config for smtp2go without an api_key signals no-credentials
## with an empty hash (subdomain/base_url defaults must not survive, or the
## DomainValidationWorker/check_essentials! empty-guards can never trigger)
config = Onetime::Mail::Mailer.send(:build_provider_config, 'smtp2go')
config
#=> {}

## build_provider_config for smtp2go contains no symbol keys
config = Onetime::Mail::Mailer.send(:build_provider_config, 'smtp2go')
config.keys.none? { |k| k.is_a?(Symbol) }
#=> true

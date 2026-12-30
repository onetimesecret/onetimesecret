# apps/web/auth/spec/config/features/platform_accepts_issuer_spec.rb
#
# frozen_string_literal: true

require_relative '../../spec_helper'
require 'climate_control'
require 'rodauth'

# The namespace the feature file reopens, as in omniauth_providers_spec.rb.
module Auth; end
Auth.const_set(:Config, Class.new(Rodauth::Auth)) unless defined?(Auth::Config)
Auth::Config.const_set(:Features, Module.new) unless Auth::Config.const_defined?(:Features, false)
require_relative '../../../config/features/omniauth'

RSpec.describe 'Auth::Config::Features::OmniAuth.platform_accepts_issuer?' do
  let(:directory) { '11111111-2222-3333-4444-555555555555' }
  let(:other) { '99999999-2222-3333-4444-555555555555' }

  def accepts?(provider, issuer, env)
    clear = %w[OIDC_ISSUER OIDC_CLIENT_ID OIDC_ROUTE_NAME ENTRA_TENANT_ID ENTRA_CLIENT_ID ENTRA_CLIENT_SECRET ENTRA_ROUTE_NAME].to_h { |k| [k, nil] }
    ClimateControl.modify(clear.merge(env)) do
      Auth::Config::Features::OmniAuth.platform_accepts_issuer?(provider: provider, issuer: issuer)
    end
  end

  it 'compares an OIDC issuer exactly, on the same route only', :aggregate_failures do
    env = { 'OIDC_ISSUER' => 'https://idp.test', 'OIDC_CLIENT_ID' => 'id' }

    expect(accepts?('oidc', 'https://idp.test', env)).to be(true)
    expect(accepts?('oidc', 'https://other.test', env)).to be(false)
    expect(accepts?('other-route', 'https://idp.test', env)).to be(false)
  end

  it 'compares the directory of an Entra issuer, and accepts every directory for a named tenant', :aggregate_failures do
    credentials = { 'ENTRA_CLIENT_ID' => 'id', 'ENTRA_CLIENT_SECRET' => 'secret' }
    issuer      = "https://login.microsoftonline.com/#{directory}/v2.0"

    expect(accepts?('entra', issuer, credentials.merge('ENTRA_TENANT_ID' => directory.upcase))).to be(true)
    expect(accepts?('entra', issuer, credentials.merge('ENTRA_TENANT_ID' => other))).to be(false)
    expect(accepts?('entra', issuer, credentials.merge('ENTRA_TENANT_ID' => 'common'))).to be(true)
  end

  it 'is false when the main site has no credentials for the provider' do
    expect(accepts?('oidc', 'https://idp.test', 'OIDC_ISSUER' => 'https://idp.test')).to be(false)
  end
end

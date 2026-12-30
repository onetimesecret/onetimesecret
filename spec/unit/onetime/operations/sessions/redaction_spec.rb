# spec/unit/onetime/operations/sessions/redaction_spec.rb
#
# frozen_string_literal: true

# What the admin session view shows of a session payload.

require 'spec_helper'
require 'onetime/entitlement_preview'
require 'onetime/operations/sessions/redaction'
require 'onetime/sso_provider/flow_session_keys'

RSpec.describe Onetime::Operations::Sessions::Redaction do
  let(:sid)    { 'ab' * 32 }
  let(:marker) { described_class::MARKER }

  def shown(data)
    described_class.payload(data)
  end

  it 'hides the names of the preview sets, which contain the session id, and shows the plan' do
    names  = Onetime::EntitlementPreview::SESSION_SET_KEYS.map(&:to_s)
    data   = names.to_h { |name| [name, "session:#{sid}:#{name.delete_suffix('_key')}"] }
    result = shown(data.merge('entitlement_preview_planid' => 'identity_plus_v1'))

    expect(result.to_s).not_to include(sid)
    expect(result.slice(*names).values).to all(eq(marker))
    expect(result['entitlement_preview_planid']).to eq('identity_plus_v1')
  end

  it 'hides an earlier id of the same session as well, which a renewed session keeps in these names' do
    earlier = 'cd' * 32

    expect(shown('entitlement_preview_grants_key' => "session:#{earlier}:entitlement_preview_grants").to_s)
      .not_to include(earlier)
  end

  # Tokens Rodauth can keep in the session. The routes here fill only some.
  %w[
    csrf email_auth_key reset_password_key verify_account_key
    verify_login_change_key unlock_account_key webauthn_hmac
  ].each do |name|
    it "hides #{name}" do
      expect(shown(name => 'livetoken0123456789')).to eq(name => marker)
    end
  end

  it 'hides the state of an SSO round trip' do
    keys = Onetime::SsoProvider::FlowSessionKeys::ALL
    data = keys.to_h { |key| [key, { 'state' => 'livetoken0123456789' }] }

    expect(shown(data).values).to all(eq(marker))
  end

  it 'hides the remembered SSO sign-ins, which have the state as a key name' do
    expect(shown('omniauth.sign_ins' => { 'livetoken0123456789' => { 'origin' => '/' } }))
      .to eq('omniauth.sign_ins' => marker)
  end

  it 'hides return paths, which can contain an invitation or secret token' do
    data = %w[auth_redirect login_redirect two_factor_auth_redirect omniauth.origin]
      .to_h { |key| [key, '/invite/livetoken0123456789'] }

    expect(shown(data).to_s).not_to include('livetoken')
  end

  it 'hides a field nobody has listed, and the preview of a value that cannot be read' do
    expect(shown('added_later' => 'x', '_raw' => 'abc')).to eq('added_later' => marker, '_raw' => marker)
  end

  it 'shows identity, sign-in state and the selected context as they are' do
    data = {
      'authenticated' => true, 'authenticated_at' => 1_700_000_000,
      'authenticated_by' => %w[password totp], 'external_id' => 'ur_alice',
      'email' => 'alice@example.com', 'account_id' => 42, 'role' => 'customer',
      'organization_id' => 'org_1', 'domain_context' => 'example.com',
      'awaiting_mfa' => false
    }

    expect(shown(data)).to eq(data)
  end

  it 'shows the listed parts of a nested entry and hides the rest of it' do
    data = {
      'impersonation' => { 'target_extid' => 'ur_bob', 'reason' => 'ticket 7', 'added_later' => 'x' },
      'elevated_until' => { 'extid' => 'ur_colonel', 'exp' => 1_700_000_900 },
      'authenticated_surface' => { 'kind' => 'canonical' },
    }

    expect(shown(data)).to eq(
      'impersonation' => { 'target_extid' => 'ur_bob', 'reason' => 'ticket 7', 'added_later' => marker },
      'elevated_until' => { 'extid' => 'ur_colonel', 'exp' => 1_700_000_900 },
      'authenticated_surface' => { 'kind' => 'canonical' },
    )
  end

  it 'hides a listed field that contains something nested, and a nested entry that is not a hash' do
    expect(shown('email' => { 'token' => 'x' }, 'authenticated_by' => [['x']], 'impersonation' => 'x'))
      .to eq('email' => marker, 'authenticated_by' => marker, 'impersonation' => marker)
  end

  it 'keeps a missing value missing' do
    expect(shown('entitlement_preview_grants_key' => nil, 'authenticated_surface' => nil))
      .to eq('entitlement_preview_grants_key' => nil, 'authenticated_surface' => nil)
  end

  it 'does not change the payload it is given' do
    data = { 'csrf' => 'live', 'impersonation' => { 'added_later' => 'x' } }

    expect { shown(data) }.not_to(change { Marshal.load(Marshal.dump(data)) })
  end
end

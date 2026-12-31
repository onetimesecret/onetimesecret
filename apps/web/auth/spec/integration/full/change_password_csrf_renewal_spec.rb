# apps/web/auth/spec/integration/full/change_password_csrf_renewal_spec.rb
#
# frozen_string_literal: true

# A full-mode password change moves the kept session to a new id
# (apps/web/auth/config/hooks/account.rb, after_change_password). The CSRF
# secrets belong to the id they were issued under
# (Onetime::Session::CsrfToken), so they do not cross with the session data.
#
# LANE: full-sqlite (tests/lanes/run full-sqlite).

require_relative '../../spec_helper'

RSpec.describe 'CSRF token renewal at a full-mode password change', :full_auth_mode, type: :integration do
  let(:email) { "change-csrf-#{SecureRandom.hex(6)}@example.com" }

  def current_sid
    rack_mock_session.cookie_jar['onetime.session']
  end

  def blob_for(sid)
    store = Onetime::Operations::Sessions::Store
    store.load_data(
      Familia.dbclient,
      store.find_key(Familia.dbclient, sid),
      codec: Onetime::Session::Codec.from_config,
    )
  end

  def logout_with(token)
    header 'Content-Type', 'application/json'
    header 'Accept', 'application/json'
    header 'X-CSRF-Token', token
    post '/auth/logout', '{}'
    last_response
  end

  it 'refuses a token from before the change and accepts the one on its response', :aggregate_failures do
    seed_account_with_password(email)
    csrf_login(email)
    expect(last_response.status).to eq(200), last_response.body
    old_sid    = current_sid
    old_token  = fetch_csrf_token
    old_secret = blob_for(old_sid).fetch('csrf')

    csrf_json_post(
      '/auth/change-password',
      password: AuthTestConstants::TEST_PASSWORD,
      'new-password': "Rotated-#{SecureRandom.hex(8)}",
    )
    expect(last_response.status).to eq(200), last_response.body
    new_token = last_response.headers['X-CSRF-Token']

    expect(current_sid).not_to eq(old_sid)
    blob = blob_for(current_sid)
    expect(blob).to include('authenticated' => true, 'email' => email)
    expect(blob['csrf']).not_to eq(old_secret)

    expect(logout_with(old_token).status).to eq(403)
    expect(logout_with(new_token).status).to eq(200), last_response.body
  end
end

# apps/web/auth/spec/integration/full/account_of_removed_customer_sign_in_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration — an accounts row belongs to the customer it names
# =============================================================================
#
# accounts.external_id names the customer record of an account. A record can be
# removed while the row stays (an account closed while the install ran in simple
# mode), and the address can then belong to a new record of somebody else. A
# sign-in to the row must not reach that record, and the password of that
# record must not sign in to the row.
#
# RUN:
#   tests/lanes/run full-sqlite --only \
#     apps/web/auth/spec/integration/full/account_of_removed_customer_sign_in_spec.rb
#
# =============================================================================

require_relative '../../spec_helper'
require 'rack/test'
require_relative '../../support/sso_link_flow_helper'

RSpec.describe 'Sign-in to an account whose customer record is gone', type: :integration do
  include Rack::Test::Methods
  include SsoLinkFlowHelper

  let(:email) { unique_test_email('removed-customer') }
  let(:password) { AuthTestConstants::TEST_PASSWORD }
  let(:account_id) { seed_account_with_password(email) }
  let(:account) { auth_db[:accounts].where(id: account_id) }

  before(:all) { boot_onetime_app }

  before do
    allow(Onetime::Jobs::Publisher).to receive_messages(enqueue_email: true, enqueue_email_raw: true)
    allow(Auth::Logging).to receive(:log_auth_event).and_call_original
    account_id
  end

  after { Onetime::Customer.find_by_email(email)&.destroy! }

  def attempt_login(login, password)
    clear_cookies
    header 'Content-Type', nil
    header 'Content-Length', nil
    header 'Accept', 'application/json'
    get '/auth'
    token = last_response.headers['X-CSRF-Token']

    header 'Content-Type', 'application/json'
    header 'X-CSRF-Token', token if token
    post '/auth/login', JSON.generate(login: login, password: password, shrimp: token)
    last_response
  end

  def signed_in_as
    header 'Content-Type', nil
    header 'Content-Length', nil
    header 'Accept', 'application/json'
    get '/api/account/'
    JSON.parse(last_response.body)['user_id'] if last_response.status == 200
  end

  def remove_customer
    customer = Onetime::Customer.find_by_email(email)
    customer.destroy!
    customer.extid
  end

  def new_customer_at_address(password: nil)
    customer = Onetime::Customer.create!(email: email)
    if password
      customer.update_passphrase(password)
      customer.save
    end
    customer
  end

  context 'when another customer has the address' do
    let!(:removed_extid) { remove_customer }
    let!(:newcomer) { new_customer_at_address }

    it 'refuses the password of the account and leaves both records as they were', :aggregate_failures do
      response = attempt_login(email, password)

      expect(response.status).to eq(403)
      expect(JSON.parse(response.body)['error']).to include('administrator')
      expect(signed_in_as).to be_nil
      expect(account.get(:external_id)).to eq(removed_extid)
      expect(auth_db[:account_active_session_keys].where(account_id: account_id).count).to eq(0)
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :login_blocked_account_of_removed_customer,
        hash_including(account_id: account_id, external_id: newcomer.extid),
      )
    end

    it 'answers a wrong password as for any other account', :aggregate_failures do
      response = attempt_login(email, 'WrongPassword1!')

      expect(response.status).to eq(401)
      expect(JSON.parse(response.body)['field-error']).to eq(['password', 'Invalid email or password'])
    end

    it 'does not take the password of the other customer', :aggregate_failures do
      auth_db[:account_password_hashes].where(id: account_id).delete
      newcomer.update_passphrase('Newcomer-Pass-1!')
      newcomer.save

      expect(attempt_login(email, 'Newcomer-Pass-1!').status).to eq(401)
      expect(auth_db[:account_password_hashes].where(id: account_id).count).to eq(0)
    end

    it 'binds no SSO identity through the sign-in interstitial', :aggregate_failures do
      challenge = mint_link_challenge(email: email, uid: "sub-#{SecureRandom.hex(8)}", account_id: account_id)
      response  = post_link_sso(token: challenge.token, password: password)

      expect(response.status).to eq(403), response.body
      expect(auth_db[:account_identities].where(account_id: account_id).count).to eq(0)
      expect(signed_in_as).to be_nil
    end

    # Rodauth read the row before it checked the password.
    it 'is accepted when another sign-in has linked the row in the meantime', :aggregate_failures do
      checks = 0
      allow(Auth::Operations::SyncSession).to receive(:other_customer_at_address).and_wrap_original do |check, row|
        account.update(external_id: newcomer.extid) if (checks += 1) == 1
        check.call(row)
      end

      expect(attempt_login(email, password).status).to eq(200)
      expect(checks).to eq(2)
      expect(signed_in_as).to eq(newcomer.extid)
      expect(account.get(:external_id)).to eq(newcomer.extid)
    end

    it 'is accepted once an operator has linked the row', :aggregate_failures do
      account.update(external_id: newcomer.extid)

      expect(attempt_login(email, password).status).to eq(200)
      expect(signed_in_as).to eq(newcomer.extid)
    end
  end

  # The customer moved to another address and the row did not (a half-completed
  # email change).
  it 'does not take the password of a customer at the address when the row names another one', :aggregate_failures do
    auth_db[:account_password_hashes].where(id: account_id).delete
    remove_customer
    owner = Onetime::Customer.create!(email: "moved-#{email}")
    account.update(external_id: owner.extid)
    new_customer_at_address(password: 'Newcomer-Pass-1!')

    expect(attempt_login(email, 'Newcomer-Pass-1!').status).to eq(401)
    expect(signed_in_as).to be_nil
    expect(auth_db[:account_password_hashes].where(id: account_id).count).to eq(0)
  ensure
    owner&.destroy!
  end

  it 'still makes a new record when nobody has the address', :aggregate_failures do
    removed_extid = remove_customer

    expect(attempt_login(email, password).status).to eq(200)
    recreated = Onetime::Customer.find_by_email(email)
    expect(recreated.extid).not_to eq(removed_extid)
    expect(signed_in_as).to eq(recreated.extid)
    expect(account.get(:external_id)).to eq(recreated.extid)
  end

  it 'still links a row that names no customer to the one at its address', :aggregate_failures do
    customer = Onetime::Customer.find_by_email(email)
    account.update(external_id: nil)

    expect(attempt_login(email, password).status).to eq(200)
    expect(signed_in_as).to eq(customer.extid)
    expect(account.get(:external_id)).to eq(customer.extid)
  end

  it 'still takes the simple mode password of the customer the row names', :aggregate_failures do
    auth_db[:account_password_hashes].where(id: account_id).delete
    customer = Onetime::Customer.find_by_email(email)
    customer.update_passphrase('Simple-Mode-1!')
    customer.save

    expect(attempt_login(email, 'Simple-Mode-1!').status).to eq(200)
    expect(signed_in_as).to eq(customer.extid)
  end
end

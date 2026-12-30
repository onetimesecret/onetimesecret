# apps/web/auth/spec/integration/full/create_account_optional_params_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration - optional sign-up parameters in FULL mode
# =============================================================================
#
# POST /auth/create-account also takes a plan selection (`product`,
# `interval`) and a return path (`redirect`). They are stored on the Customer
# by after_create_account, which runs inside the transaction that writes the
# accounts row. A step that raises there takes the accounts row back and leaves
# the Customer, and the address can then not sign up again. So these values
# never end a sign-up, and what is stored of them has a limit.
#
# RUN:
#   tests/lanes/run --only apps/web/auth/spec/integration/full/create_account_optional_params_spec.rb
#
# =============================================================================

require_relative '../../spec_helper'
require 'rack/test'

RSpec.describe 'Optional sign-up parameters, full mode', type: :integration do
  include Rack::Test::Methods

  before(:all) do
    boot_onetime_app
  end

  before do
    unless defined?(Auth::Database) && Auth::Database.connection
      skip 'Auth database not configured (run with AUTH_DATABASE_URL set)'
    end

    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw).and_return(true)
  end

  after do
    customer&.destroy!
  end

  let(:email) { "optional-params-#{SecureRandom.hex(8)}@example.com" }

  def sign_up(extra = {}, query: nil)
    clear_cookies
    header 'Content-Type', nil
    header 'Accept', 'application/json'
    get '/auth'
    token = last_response.headers['X-CSRF-Token']

    header 'Content-Type', 'application/json'
    header 'X-CSRF-Token', token if token
    fields = {
      login: email,
      'login-confirm': email,
      password: 'SecureP@ss123',
      'password-confirm': 'SecureP@ss123',
      shrimp: token,
    }
    post ['/auth/create-account', query].compact.join('?'), JSON.generate(fields.merge(extra))
    last_response
  end

  def account_row
    Auth::Database.connection[:accounts].where(email: email).first
  end

  def customer
    Onetime::Customer.find_by_email(email)
  end

  def stored_intent
    value = customer.pending_plan_intent.value
    value && JSON.parse(value)
  end

  def expect_complete_sign_up(response)
    expect(response.status).to eq(200), response.body
    expect(account_row).not_to be_nil
    expect(customer&.extid).to eq(account_row[:external_id])
  end

  it 'stores an ordinary plan selection' do
    expect_complete_sign_up(sign_up({ product: 'identity_plus_v1', interval: 'monthly' }))

    expect(stored_intent).to include(
      'product' => 'identity_plus_v1',
      'interval' => 'monthly',
      'source_url' => '/auth/create-account',
    )
  end

  it 'takes the plan selection from the query string too' do
    expect_complete_sign_up(sign_up(query: 'product=identity_plus_v1&interval=yearly'))

    expect(stored_intent).to include('product' => 'identity_plus_v1', 'interval' => 'yearly')
  end

  %w[product interval].each do |name|
    it "does not store a plan selection with an oversized #{name}" do
      values = { 'product' => 'identity_plus_v1', 'interval' => 'monthly' }.merge(name => 'x' * 100_000)

      expect_complete_sign_up(sign_up(values))
      expect(stored_intent).to be_nil
    end
  end

  it 'does not store the query string of the request' do
    expect_complete_sign_up(
      sign_up(query: "product=identity_plus_v1&interval=monthly&other=#{'x' * 100_000}"),
    )

    expect(customer.pending_plan_intent.value.bytesize).to be < 1024
  end

  it 'completes the sign-up when the plan selection cannot be stored' do
    allow_any_instance_of(Onetime::Customer).to receive(:pending_plan_intent=).and_raise(Redis::CannotConnectError)

    expect_complete_sign_up(sign_up({ product: 'identity_plus_v1', interval: 'monthly' }))
  end

  it 'completes the sign-up when the return path cannot be stored' do
    allow_any_instance_of(Onetime::Customer).to receive(:pending_auth_redirect=).and_raise(Redis::CannotConnectError)

    expect_complete_sign_up(sign_up({ redirect: '/account' }))
  end

  # The method is there only when billing is on, so it is defined here.
  it 'answers a new and a duplicate sign-up alike when the plan lookup fails' do
    name     = :add_billing_redirect_to_response
    original = Auth::Config.instance_method(name) if Auth::Config.method_defined?(name, false)
    called   = false
    Auth::Config.define_method(name) do
      called = true
      raise Redis::CannotConnectError
    end

    fresh = sign_up
    expect_complete_sign_up(fresh)
    expect(called).to be(true)

    # A second sign-up for the address must not be told apart from the first.
    duplicate = sign_up
    expect([duplicate.status, duplicate.body]).to eq([fresh.status, fresh.body])
  ensure
    Auth::Config.remove_method(name)
    Auth::Config.define_method(name, original) if original
  end
end

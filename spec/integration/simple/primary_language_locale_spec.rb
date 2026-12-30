# spec/integration/simple/primary_language_locale_spec.rb
#
# frozen_string_literal: true

# Otto::Locale::Middleware also accepts the primary code of a regional locale
# ('fr' where the app ships fr_FR and fr_CA). No translations are loaded under
# that code, so a mail or a message built with it raised I18n::InvalidLocale and
# the request failed.
# Middleware::I18nLocale turns the code into a locale the app ships before any
# application reads it.
#
# These examples render the mail for real: only the transport is replaced.
#
# Run: tests/lanes/run simple --only spec/integration/simple/primary_language_locale_spec.rb

require_relative '../integration_spec_helper'

RSpec.describe 'A request in a primary language code, simple mode', :aggregate_failures, type: :integration do
  include_context 'auth_rack_test'

  let(:registered) { "locale-known-#{SecureRandom.hex(8)}@integration-test.example.com" }
  let(:unregistered) { "locale-unknown-#{SecureRandom.hex(8)}@integration-test.example.com" }
  let(:deliveries) { [] }
  let(:app) do
    @primary_language_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  # Forced: some specs in this lane leave I18n.available_locales at [:en], and a
  # plain boot! reuses the completed boot without setting the list again.
  before(:all) { Onetime.boot!(:test, force: true) }

  before do
    skip 'requires simple auth mode' unless Onetime.auth_config.simple_enabled?

    # Precondition: the regional locale is configured and its primary code is not.
    expect(I18n.available_locales).to include(:fr_FR)
    expect(I18n.available_locales).not_to include(:fr)

    # The real publisher and the real templates, up to the transport.
    allow(Onetime::Mail::Mailer).to receive(:dispatch) { |_backend, mail| deliveries << mail }
    clear_cookies
  end

  def verified_customer
    Onetime::Customer.create!(email: registered, verified: true, verified_by: 'legacy')
  end

  # Sign-up mail goes out on a thread, so it can arrive after the answer.
  def delivery_to(address)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    loop do
      mail = deliveries.find { |sent| sent[:to] == address }
      return mail if mail || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
  end

  def request_reset(login, query: '', headers: {})
    clear_cookies
    headers.each { |name, value| header(name, value) }
    post_json "/auth/reset-password-request#{query}", { login: login }
    [last_response.status, last_response.body]
  ensure
    headers.each_key { |name| header(name, nil) }
  end

  {
    'the locale parameter' => { query: '?locale=fr' },
    'Accept-Language' => { headers: { 'Accept-Language' => 'fr' } },
    'Accept-Language with a region the app does not ship' => { headers: { 'Accept-Language' => 'fr-BE' } },
  }.each do |source, request|
    it "answers a password reset request the same with and without an account (#{source})" do
      verified_customer

      with_account    = request_reset(registered, **request)
      without_account = request_reset(unregistered, **request)

      expect(with_account.first).to eq(200), with_account.last
      expect(with_account).to eq(without_account)
      expect(deliveries.map { |mail| mail[:to] }).to eq([registered])
      expect(deliveries.first[:subject]).to eq(
        I18n.t('email.password_request.subject', locale: :fr_FR, display_domain: OT.conf.get('site.host')),
      )
    end
  end

  it 'completes a sign-up and sends its mail' do
    post_json '/auth/create-account?locale=fr', { login: unregistered, password: 'Primary-Lang1234!', agree: true }

    expect(last_response.status).to eq(200), last_response.body
    mail = delivery_to(unregistered)
    expect(mail).not_to be_nil
    expect(mail[:subject]).to start_with(I18n.t('email.welcome.subject', locale: :fr_FR, product_name: '').strip)
  end
end

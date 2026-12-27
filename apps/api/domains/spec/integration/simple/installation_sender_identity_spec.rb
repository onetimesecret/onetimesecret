# apps/api/domains/spec/integration/simple/installation_sender_identity_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration tests for the provider sender identity that the
# installation's own mail is sent with
# =============================================================================
#
# A mail provider has one sender identity per sender domain. A sender config
# can name the domain that the installation's own sender address
# (emailer.from) is on. Removing that sender config, or the custom domain it
# belongs to, must leave the identity in place:
#
#   DELETE /api/domains/:extid/email-config
#   POST   /api/domains/:extid/remove
#
# The provider teardown runs for real (Operations::DeleteSenderDomain and the
# SES strategy) against a stubbed SES client, which records the requests it
# gets. The strategy's client is replaced before it is built.
#
# REQUIREMENTS: as domain_sender_config_spec.rb (Valkey on port 2163,
# AUTHENTICATION_MODE=simple).
#
# RUN:
#   tests/lanes/run simple --only apps/api/domains/spec/integration/simple/installation_sender_identity_spec.rb
#
# =============================================================================

require_relative File.join(Onetime::HOME, 'spec', 'integration', 'integration_spec_helper')
require 'onetime/mail/sender_strategies'
require 'onetime/operations/delete_sender_domain'

RSpec.describe 'Sender identity that the installation sends with', type: :integration do
  include Rack::Test::Methods
  include CsrfTestHelpers

  def app
    @rack_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) do
    Onetime.boot! :test
  end

  let(:model) { Onetime::CustomDomain::MailerConfig }
  let(:test_run_id) { SecureRandom.hex(8) }
  let(:sign_in_phrase) { "Pw-#{SecureRandom.hex(8)}!" }
  let(:tenant_domain) { "mail-#{test_run_id}.acme-corp.example.com" }

  let!(:test_owner) do
    customer          = Onetime::Customer.new(email: "owner-#{test_run_id}@test.local")
    customer.update_passphrase(sign_in_phrase)
    customer.verified = 'true'
    customer.role     = 'customer'
    customer.save
    customer
  end

  # In standalone/test mode (billing disabled) every organization has the
  # custom_mail_sender entitlement.
  let!(:test_organization) do
    Onetime::Organization.create!("Test Org #{test_run_id}", test_owner, "contact-#{test_run_id}@test.local")
  end

  let!(:test_custom_domain) do
    domain = Onetime::CustomDomain.new(display_domain: tenant_domain, org_id: test_organization.org_id)
    domain.save
    Onetime::CustomDomain.display_domain_index.put(tenant_domain, domain.domainid)
    domain
  end

  let(:strategy) { Onetime::Mail::SenderStrategies.for_provider('ses') }
  let(:ses_client) { Aws::SESV2::Client.new(region: 'us-east-1', stub_responses: true) }
  let(:events) { [] }
  let(:app_log) { double('App logger', debug: nil, info: nil, warn: nil) }

  before do
    require 'aws-sdk-sesv2'
    enable_sender_feature_flag
    installation_sends_from('system@installation.test')
    # Signing in builds the app, which loads the API logic classes that the
    # stubs below name.
    sign_in(test_owner)
    allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).with('ses').and_return(strategy)
    allow(strategy).to receive(:build_ses_client).and_return(ses_client)
    allow(OT).to receive(:info).and_call_original
    allow(OT).to receive(:info).with('[DOMAIN_SENDER_CONFIG] domain_sender_config_deleted', anything) do |_, payload|
      events << JSON.parse(payload)
    end
    allow_any_instance_of(DomainsAPI::Logic::Domains::RemoveDomain).to receive(:app_logger).and_return(app_log)

    model.create!(domain_id: test_custom_domain.identifier, provider: 'ses', from_address: 'noreply@example.com')
  end

  after do
    model.delete_for_domain!(test_custom_domain.identifier) rescue nil
    Onetime::CustomDomain.display_domain_index.remove(tenant_domain) rescue nil
    test_custom_domain&.destroy! rescue nil
    test_organization&.destroy! rescue nil
    test_owner&.destroy! rescue nil
  end

  def enable_sender_feature_flag
    real_conf             = OT.conf.dup
    real_conf['features'] = (real_conf['features'] || {}).merge(
      'organizations' => (real_conf.dig('features', 'organizations') || {}).merge('custom_mail_enabled' => true),
    )
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(real_conf))
  end

  def sign_in(customer)
    reset_csrf_token
    csrf_post '/auth/login', { login: customer.email, password: sign_in_phrase }
    reset_csrf_token
  end

  # Sets emailer.from, the installation's sender address, in the
  # configuration that the removal reads.
  def installation_sends_from(address)
    conf            = OT.conf.dup
    conf['emailer'] = (conf['emailer'] || {}).merge('from' => address)
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
  end

  def json_body
    JSON.parse(last_response.body)
  end

  def ses_requests
    ses_client.api_requests.map { |request| [request[:operation_name], request[:params]] }
  end

  # The installation's address in the forms emailer.from can have, each on
  # the sender config's domain or on a subdomain of it.
  installation_addresses = [
    'secure@example.com',
    'Onetime Secret <secure@example.com>',
    'secure@mail.example.com',
  ].freeze

  describe 'DELETE /api/domains/:extid/email-config' do
    let(:path) { "/api/domains/#{test_custom_domain.extid}/email-config" }

    it 'deletes the identity when the installation sends from another domain' do
      csrf_delete path

      expect(last_response.status).to eq(200), last_response.body
      expect(ses_requests).to eq([[:delete_email_identity, { email_identity: 'example.com' }]])
      expect(events.first['details']).to include('provider_cleanup' => 'completed', 'provider_outcome' => 'deleted')
    end

    installation_addresses.each do |address|
      it "keeps the identity while the installation sends from #{address}" do
        installation_sends_from(address)

        csrf_delete path

        expect(last_response.status).to eq(200), last_response.body
        expect(json_body).to include('success' => true)
        expect(model.find_by_domain_id(test_custom_domain.identifier)).to be_nil
        expect(ses_requests).to be_empty
        expect(events.size).to eq(1)
        expect(events.first['details']).to include('config_deleted' => true, 'lease_lost' => false,
          'provider_cleanup' => 'completed', 'provider_outcome' => 'kept')
        expect(model.sender_identity_lock(test_custom_domain.identifier).locked?).to be false
      end
    end
  end

  describe 'POST /api/domains/:extid/remove' do
    let(:path) { "/api/domains/#{test_custom_domain.extid}/remove" }

    def expect_domain_removed_with(sender_cleanup)
      expect(last_response.status).to eq(200), last_response.body
      expect(json_body).to include('message' => "Removed #{tenant_domain}")
      expect(test_custom_domain.exists?).to be false
      expect(model.exists_for_domain?(test_custom_domain.identifier)).to be false
      expect(app_log).to have_received(:info).with('[RemoveDomain] Domain removed',
        hash_including(event: 'domain_removed', domain_extid: test_custom_domain.extid, sender_cleanup: sender_cleanup)).once
    end

    it 'removes the domain and deletes the identity when the installation sends from another domain' do
      csrf_post path

      expect_domain_removed_with('deleted')
      expect(ses_requests).to eq([[:delete_email_identity, { email_identity: 'example.com' }]])
    end

    installation_addresses.each do |address|
      it "removes the domain and keeps the identity while the installation sends from #{address}" do
        installation_sends_from(address)

        csrf_post path

        expect_domain_removed_with('kept')
        expect(ses_requests).to be_empty
      end
    end
  end
end

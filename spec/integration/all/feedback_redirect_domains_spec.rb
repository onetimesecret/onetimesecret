# spec/integration/all/feedback_redirect_domains_spec.rb
#
# frozen_string_literal: true

# GET /feedback through the real DomainStrategy middleware, with the
# custom-domain axis ON.
#
# spec/integration/all/routes_spec.rb covers the route with domains off, where
# the middleware classifies every host :canonical. Here the host decides: the
# operator's host redirects to the contact URL, and a verified custom domain
# or an unknown host is Not Found.
#
# Run: tests/lanes/run full-sqlite --only spec/integration/all/feedback_redirect_domains_spec.rb

require_relative '../integration_spec_helper'
require_relative '../../../apps/web/auth/spec/support/domains_enabled_context'

RSpec.describe 'GET /feedback by host', type: :integration do
  # The 'domains enabled' context boots the app through this hook. The auth
  # suite defines its own; here loading config.ru is the boot, as in
  # routes_spec.rb.
  def boot_onetime_app
    @app ||= Rack::Builder.parse_file('config.ru')
  end

  include_context 'domains enabled'

  let(:contact_url) { 'https://help.example.net/intake/support' }
  let(:run_id) { SecureRandom.hex(8) }
  let(:custom_host) { "secrets-#{run_id}.acme-corp.example.com" }

  let!(:organization) do
    owner = Onetime::Customer.new(email: "owner-#{run_id}@test.local")
    owner.save
    Onetime::Organization.create!("Feedback Redirect Org #{run_id}", owner, 'contact@test.local')
  end

  let!(:custom_domain) do
    domain          = Onetime::CustomDomain.new(display_domain: custom_host, org_id: organization.org_id)
    domain.verified = true
    domain.save
    Onetime::CustomDomain.display_domain_index.put(custom_host, domain.domainid)
    domain
  end

  before do
    allow(Onetime::Config).to receive(:site_contact_url).and_return(contact_url)
  end

  after do
    Onetime::CustomDomain.display_domain_index.remove(custom_host)
    custom_domain&.destroy!
    organization&.destroy!
  end

  def get_feedback(host)
    env = nil
    app = boot_onetime_app
    spy = lambda do |rack_env|
      env = rack_env
      app.call(rack_env)
    end
    response = Rack::MockRequest.new(spy).get('/feedback', 'HTTP_HOST' => host)
    [response, env]
  end

  it 'redirects on the canonical host' do
    response, env = get_feedback(canonical_host)

    expect(env['onetime.domain_strategy']).to eq(:canonical)
    expect(response.status).to eq(302)
    expect(response.headers['location']).to eq(contact_url)
  end

  it 'is Not Found on a verified custom domain' do
    response, env = get_feedback(custom_host)

    expect(env['onetime.domain_strategy']).to eq(:custom)
    expect(response.status).to eq(404)
    expect(response.headers['location']).to be_nil
  end

  it 'does not redirect on a host the installation does not know' do
    response, env = get_feedback("unknown-#{run_id}.example.com")

    expect(env['onetime.domain_strategy']).not_to eq(:canonical)
    expect(response.status).not_to eq(302)
    expect(response.headers['location']).to be_nil
  end
end

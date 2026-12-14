# apps/api/domains/spec/integration/simple/domain_brand_removed_spec.rb
#
# frozen_string_literal: true

# PUT /api/domains/:extid/brand for a domain removed during the request.
#
# The request loads the domain, then saves it with the new brand settings. A
# domain removed between the two (another request ran Domains::Teardown) is
# not stored again by that save. The reply is a 404: the domain no longer
# exists. Not a 500, and not a 200 that wrote the record back.
#
# Runs through the full Rack::URLMap with a real session (simple auth mode).

require_relative File.join(Onetime::HOME, 'spec', 'integration', 'integration_spec_helper')

RSpec.describe 'PUT /api/domains/:extid/brand for a removed domain', type: :integration do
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

  let(:test_run_id) { SecureRandom.hex(8) }
  let(:test_password) { 'Test123!@#' }

  let!(:owner) do
    customer = Onetime::Customer.new(email: "brand-removed-#{test_run_id}@test.local")

    customer.update_passphrase(test_password)
    customer.verified = 'true'
    customer.role     = 'customer'
    customer.save
    customer
  end

  # Billing is off in the test env, so the organization has the standalone
  # entitlements, custom_branding among them.
  let!(:organization) do
    Onetime::Organization.create!("Brand Removed Org #{test_run_id}", owner, "contact-#{test_run_id}@test.local")
  end

  let!(:domain) { Onetime::CustomDomain.create!("brand-#{test_run_id}.example.com", organization.objid) }

  after do
    Onetime::CustomDomain.find_by_identifier(domain.identifier)&.destroy!
    organization.destroy!
    owner.destroy!
  end

  def login_as(customer)
    reset_csrf_token
    csrf_post '/auth/login', { login: customer.email, password: test_password }
    reset_csrf_token
  end

  def update_brand
    csrf_put "/api/domains/#{domain.extid}/brand", { brand: { product_name: 'Acme' } }
    last_response.status
  end

  before { login_as(owner) }

  it 'updates the brand of a stored domain (control)' do
    expect(update_brand).to eq(200)
  end

  it 'answers 404 and does not store the domain again when it is removed during the request', :aggregate_failures do
    # Runs after the request loaded the domain and before it saves it.
    allow(Onetime::CustomDomain::BrandSettings).to receive(:validate!).and_wrap_original do |original, *args|
      Onetime::CustomDomain.find_by_identifier(domain.identifier).destroy!
      original.call(*args)
    end

    expect(update_brand).to eq(404)
    expect(JSON.parse(last_response.body)['error']).to eq('The custom domain no longer exists')
    expect(domain.exists?).to be(false)
  end
end

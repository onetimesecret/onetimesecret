# apps/api/domains/spec/integration/simple/domain_config_removed_spec.rb
#
# frozen_string_literal: true

# PUT and DELETE /api/domains/:extid/api-config for a domain removed, or
# moved to another organization, during the request.
#
# The per-domain config records (API, homepage, incoming, sender, sign-in,
# sign-up, SSO) are stored under their own keys, by domain id. A request
# loads the domain, checks the caller against its organization, and then
# writes the config. Every config handler writes through
# DomainsAPI::Logic::Base#guarded_config_write, which names the domain the
# request loaded; the config models then watch that domain's record with
# the config record and write only while it is still stored for the same
# organization (Onetime::Models::Features::GuardedConfigWrites.for_domain).
#
# A domain removed in between gets no config record. A domain moved in
# between keeps the config the organization it moved to has. The reply is a
# 404, as for the domain's own writes (see domain_brand_removed_spec.rb).
# The API config stands in for the others here: it has the smallest payload.
#
# Runs through the full Rack::URLMap with a real session (simple auth mode).

require_relative File.join(Onetime::HOME, 'spec', 'integration', 'integration_spec_helper')
require 'onetime/operations/domains/transfer'

RSpec.describe 'Config writes for a domain removed or moved during the request', type: :integration do
  include Rack::Test::Methods
  include CsrfTestHelpers
  include ConcurrentConfigWriterHelpers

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
  let(:moved_to) { [] }
  let(:model) { Onetime::CustomDomain::ApiConfig }

  let!(:owner) do
    customer = Onetime::Customer.new(email: "config-removed-#{test_run_id}@test.local")

    customer.update_passphrase(test_password)
    customer.verified = 'true'
    customer.role     = 'customer'
    customer.save
    customer
  end

  # Billing is off in the test env, so the organization has the standalone
  # entitlements, api_access among them.
  let!(:organization) do
    Onetime::Organization.create!("Config Removed Org #{test_run_id}", owner, "contact-#{test_run_id}@test.local")
  end

  let!(:domain) { Onetime::CustomDomain.create!("config-#{test_run_id}.example.com", organization.objid) }

  # The domain goes first: an organization that lists a domain refuses
  # removal.
  after do
    model.delete_for_domain!(domain.identifier)
    Onetime::CustomDomain.find_by_identifier(domain.identifier)&.destroy!
    moved_to.each { |org| org.destroy! if org.exists? }
    organization.destroy!
    owner.destroy!
  end

  def login_as(customer)
    reset_csrf_token
    csrf_post '/auth/login', { login: customer.email, password: test_password }
    reset_csrf_token
  end

  def put_config(enabled: true)
    csrf_put "/api/domains/#{domain.extid}/api-config", { enabled: enabled }
    last_response.status
  end

  def delete_config
    csrf_delete "/api/domains/#{domain.extid}/api-config"
    last_response.status
  end

  def error_message
    JSON.parse(last_response.body)['error']
  end

  # @return [Boolean, nil] the stored config's switch; nil without a record
  def stored_enabled
    model.find_by_domain_id(domain.identifier)&.enabled?
  end

  def destination
    other = Onetime::Organization.new(display_name: "Config Moved Org #{test_run_id}").tap(&:save)
    moved_to << other
    other
  end

  def remove_domain
    Onetime::CustomDomain.find_by_identifier(domain.identifier).destroy!
  end

  def transfer_to(other)
    Onetime::Operations::Domains::Transfer.new(
      domain: Onetime::CustomDomain.find_by_identifier(domain.identifier),
      to_org: other,
      actor: 'spec',
      dry_run: false,
    ).call
  end

  # Runs the block once, right after the request loads the domain, so the
  # request goes on with a copy read before the change.
  def after_the_request_loads_the_domain
    done = false
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap do
        next if done

        done = true
        yield
      end
    end
  end

  # Runs the block once as another request would, while the config write of
  # this request is queued and not yet committed: Familia enters the record
  # in the model's instances list inside the write's MULTI.
  def before_the_config_write_commits(&change)
    done = false
    allow(model).to receive(:instances).and_wrap_original do |original, *args|
      if Fiber[:familia_transaction] && !done
        done = true
        as_concurrent_writer(&change)
      end
      original.call(*args)
    end
  end

  before { login_as(owner) }

  def stored_org
    Onetime::CustomDomain.find_by_identifier(domain.identifier).org_id
  end

  # A domain created before the default records existed, or one whose
  # config was deleted: the PUT creates the record.
  context 'with no config stored' do
    before { model.delete_for_domain!(domain.identifier) }

    it 'stores the config of a stored domain (control)', :aggregate_failures do
      expect(put_config).to eq(200)
      expect(stored_enabled).to be(true)
    end

    it 'answers 404 and stores no config for a domain removed after the request loaded it', :aggregate_failures do
      after_the_request_loads_the_domain { remove_domain }

      expect(put_config).to eq(404)
      expect(error_message).to eq('The custom domain no longer exists')
      expect(stored_enabled).to be_nil
    end

    it 'answers 404 and stores no config when the removal commits before the new record does', :aggregate_failures do
      before_the_config_write_commits { remove_domain }

      expect(put_config).to eq(404)
      expect(error_message).to eq('The custom domain no longer exists')
      expect(stored_enabled).to be_nil
    end

    it 'answers 404 and stores no config for a domain moved after the request loaded it', :aggregate_failures do
      other = destination
      after_the_request_loads_the_domain { transfer_to(other) }

      expect(put_config).to eq(404)
      expect(error_message).to eq('The custom domain no longer exists')
      expect([stored_org, stored_enabled]).to eq([other.objid, nil])
    end

    it 'answers 404 and stores no config when the move commits before the new record does', :aggregate_failures do
      other = destination
      before_the_config_write_commits { transfer_to(other) }

      expect(put_config).to eq(404)
      expect([stored_org, stored_enabled]).to eq([other.objid, nil])
    end
  end

  # CustomDomain.create! stores an API config with the switch off.
  context 'with the config of a new domain stored' do
    it 'updates the config of a stored domain (control)', :aggregate_failures do
      expect(put_config).to eq(200)
      expect(stored_enabled).to be(true)
    end

    it 'deletes the config of a stored domain (control)', :aggregate_failures do
      expect(delete_config).to eq(200)
      expect(stored_enabled).to be_nil
    end

    it 'answers 404 and stores no config for a domain removed after the request loaded it', :aggregate_failures do
      after_the_request_loads_the_domain { remove_domain }

      expect(put_config).to eq(404)
      expect(stored_enabled).to be_nil
    end

    it 'answers 404 and leaves the config of a domain moved after the request loaded it', :aggregate_failures do
      other = destination
      after_the_request_loads_the_domain { transfer_to(other) }

      expect(put_config).to eq(404)
      expect([stored_org, stored_enabled]).to eq([other.objid, false])
    end

    it 'answers 404 and leaves the config when the move commits before the update does', :aggregate_failures do
      other = destination
      after_watched_read(model, times: 1) { as_concurrent_writer { transfer_to(other) } }

      expect(put_config).to eq(404)
      expect([stored_org, stored_enabled]).to eq([other.objid, false])
    end

    it 'answers 404 to a DELETE and keeps the config of a domain moved after the request loaded it',
      :aggregate_failures do
      other = destination
      after_the_request_loads_the_domain { transfer_to(other) }

      expect(delete_config).to eq(404)
      expect([stored_org, stored_enabled]).to eq([other.objid, false])
    end
  end

  # update_for_domain_if is the write of a caller whose input is older than
  # the record: the SSO diagnostics run switches a config on with it after
  # its provider calls (RunDiagnostics#activate_if_requested).
  describe 'a conditional update tied to the copy a caller loaded' do
    let(:guards) { Onetime::Models::Features::GuardedConfigWrites }
    let(:loaded) { Onetime::CustomDomain.find_by_identifier(domain.identifier) }

    def switch_on
      guards.for_domain(loaded) do
        model.update_for_domain_if(loaded.identifier, ->(_stored) { true }) { |stored| stored.enabled = true }
      end
    end

    it 'writes for a stored domain (control)' do
      loaded
      switch_on

      expect(stored_enabled).to be(true)
    end

    it 'refuses a domain moved to another organization since', :aggregate_failures do
      loaded
      transfer_to(destination)

      expect { switch_on }.to raise_error(Onetime::RecordNotFound)
      expect(stored_enabled).to be(false)
    end

    it 'refuses a domain removed since' do
      loaded
      remove_domain

      expect { switch_on }.to raise_error(Onetime::RecordNotFound)
    end
  end

  it 'leaves no config behind when one is written while the removal is under way', :aggregate_failures do
    # The removal has deleted the domain's configs and not yet its record:
    # the write still sees a stored domain.
    allow(Onetime::OrganizationMembership).to receive(:find_all_by_domain_scope).and_wrap_original do |original, *args|
      as_concurrent_writer { model.create!(domain_id: domain.identifier, enabled: true) }
      original.call(*args)
    end

    remove_domain

    expect(domain.exists?).to be(false)
    expect(stored_enabled).to be_nil
  end
end

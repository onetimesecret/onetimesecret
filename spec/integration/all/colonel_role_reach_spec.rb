# spec/integration/all/colonel_role_reach_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (Rack-level, real middleware stack, real Valkey)
# =============================================================================
#
# The colonel role lets an account act in any organization through the customer
# APIs, without a membership. The admin allowlists (site.admin.allowed_hosts,
# site.admin.allowed_cidrs) guard /colonel and /api/colonel. These examples pin
# that the role is in force on the customer APIs only where those lists would
# admit the request to the admin surfaces, and that a colonel's own memberships
# work everywhere.
#
# Each refusal has a control: the same request with the gate satisfied or off.
#
# RUN: tests/lanes/run simple --only spec/integration/all/colonel_role_reach_spec.rb
#
# =============================================================================

require_relative '../../spec_helper'
require_relative '../integration_spec_helper'

RSpec.describe 'Colonel role on the customer APIs', type: :integration do
  include Rack::Test::Methods

  before(:all) do
    require 'onetime'
    Onetime.boot! :test
    Onetime::Application::Registry.prepare_application_registry
  end

  before do
    @orig_admin     = OT.conf.get('site.admin')&.dup
    @orig_site_host = OT.conf.get('site.host')
    @orig_domains   = OT.conf.get('features.domains')&.dup
  end

  after do
    OT.conf.get('site')['admin']       = @orig_admin
    OT.conf.get('site')['host']        = @orig_site_host
    OT.conf.get('features')['domains'] = @orig_domains
    Onetime::Application::Registry.generate_rack_url_map
  end

  def app
    @app ||= Onetime::Application::Registry.generate_rack_url_map
  end

  # Both lists are resolved when the stack is built, so set them before the
  # first request of an example.
  def configure_admin!(allowed_hosts: [], allowed_cidrs: [])
    OT.conf.get('site')['admin']       = (@orig_admin || {}).merge(
      'allowed_hosts' => allowed_hosts, 'allowed_cidrs' => allowed_cidrs,
    )
    OT.conf.get('site')['host']        = 'example.com'
    OT.conf.get('features')['domains'] = (@orig_domains || {}).merge('default' => 'example.com')
  end

  def create_customer(role: 'customer')
    cust             = Onetime::Customer.create!(email: "#{role}-#{SecureRandom.hex(6)}@example.com")
    cust.role        = role
    cust.verified    = 'true'
    cust.verified_by = 'email'
    cust.save
    cust
  end

  let(:colonel) { create_customer(role: 'colonel') }
  let(:owner) { create_customer }
  let(:other_org) { Onetime::Organization.create!('Another workspace', owner) }
  let(:own_org) { Onetime::Organization.create!('Own workspace', colonel) }

  # The CSRF token is seeded as well: without it a change is refused before
  # any role is read.
  def api(verb, path, host: 'example.com', ip: '203.0.113.9', params: {}, session: {})
    csrf_token = Rack::Protection::AuthenticityToken.random_token
    env 'rack.session', {
      'external_id' => colonel.extid,
      'account_id' => 1,
      'authenticated' => true,
      'csrf' => csrf_token,
      Onetime::Session::Surface::KEY => Onetime::Session::Surface::CANONICAL,
    }.merge(session)
    header 'X-CSRF-Token', csrf_token
    header 'Host', host
    header 'Accept', 'application/json'
    public_send(verb, path, params, 'REMOTE_ADDR' => ip)
    last_response.status
  end

  def json_body = JSON.parse(last_response.body)

  def json_error = json_body.values_at('error', 'message').join(' ')

  def org_path(org) = "/api/organizations/#{org.extid}"

  context 'with allowed_cidrs set' do
    before { configure_admin!(allowed_hosts: ['*'], allowed_cidrs: ['198.51.100.7/32']) }

    it 'reads another organization from inside the list and not from outside it' do
      expect(api(:get, org_path(other_org), ip: '198.51.100.7')).to eq(200)
      expect(api(:get, org_path(other_org), ip: '203.0.113.9')).to eq(403)
      # A neighbour with the same masked address.
      expect(api(:get, org_path(other_org), ip: '198.51.100.8')).to eq(403)
    end

    it 'does not take the client address from a header' do
      header 'X-Forwarded-For', '198.51.100.7'

      expect(api(:get, org_path(other_org))).to eq(403)
    end

    it 'renames another organization from inside the list only' do
      rename = ->(**from) { api(:put, org_path(other_org), params: { 'display_name' => 'Renamed' }, **from) }
      stored = -> { Onetime::Organization.find_by_extid(other_org.extid).display_name }

      expect(rename.call).to eq(403)
      expect(json_error).to include('must be an organization member')
      expect(stored.call).to eq('Another workspace')

      expect(rename.call(ip: '198.51.100.7')).to eq(200)
      expect(stored.call).to eq('Renamed')
    end

    it "keeps the colonel's own organization in reach from everywhere" do
      expect(api(:get, org_path(own_org))).to eq(200)
    end

    it 'reads the brand settings of another domain from inside the list only' do
      domain = Onetime::CustomDomain.create!("tenant-#{SecureRandom.hex(4)}.example.org", other_org.objid)
      brand  = "/api/domains/#{domain.extid}/brand"

      expect(api(:get, brand, ip: '198.51.100.7')).to eq(200)
      expect(api(:get, brand)).to eq(403)
    end

    it 'applies to an API key as well' do
      domain = Onetime::CustomDomain.create!("tenant-#{SecureRandom.hex(4)}.example.org", other_org.objid)
      basic_authorize(colonel.email, colonel.regenerate_apitoken)
      read = lambda do |ip|
        header 'Host', 'example.com'
        get "/api/domains/#{domain.extid}/brand", {}, 'REMOTE_ADDR' => ip
        last_response.status
      end

      expect(read.call('198.51.100.7')).to eq(200)
      expect(read.call('203.0.113.9')).to eq(403)
    end

    it 'ends an impersonation that is used from outside the list' do
      now    = Familia.now.to_i
      marker = {
        'id' => 'imp_reach', 'target_extid' => owner.extid, 'target_email' => owner.email,
        'reason' => 'ticket', 'started_at' => now, 'expires_at' => now + 600
      }
      as_owner = { Onetime::Session::Impersonation::SESSION_KEY => marker }
      stops    = lambda do
        Onetime::ColonelAuditEvent.recent(200).select do |event|
          event['verb'] == 'customer.impersonate.stop' && event['target'] == owner.extid
        end
      end

      expect(api(:get, org_path(other_org), ip: '198.51.100.7', session: as_owner)).to eq(200)
      expect(json_body['user_id']).to eq(owner.extid)
      expect(stops.call).to be_empty

      expect(api(:get, org_path(other_org), session: as_owner)).to eq(403)
      expect(stops.call.map { |event| event.dig('detail', 'ended_by') }).to eq(['admin_refused'])
    end

    # The page it was sent from shows the customer, so a write must not reach
    # the colonel's own account.
    it 'refuses a write on the request that ends an impersonation' do
      api_key  = colonel.regenerate_apitoken
      now      = Familia.now.to_i
      as_owner = {
        Onetime::Session::Impersonation::SESSION_KEY => {
          'id' => 'imp_write', 'target_extid' => owner.extid, 'target_email' => owner.email,
          'reason' => 'ticket', 'started_at' => now, 'expires_at' => now + 600
        },
      }

      expect(api(:post, '/api/account/apitoken', session: as_owner)).to eq(403)
      expect(json_body['error_code']).to eq('impersonation_read_only')
      expect(Onetime::Customer.load(colonel.objid).apitoken?(api_key)).to be(true)
    end
  end

  context 'with allowed_hosts set' do
    before { configure_admin!(allowed_hosts: ['example.com']) }

    it 'reads another organization on the listed host and not on another one' do
      expect(api(:get, org_path(other_org))).to eq(200)
      expect(api(:get, org_path(other_org), host: 'elsewhere.example.org')).to eq(403)
      expect(api(:get, org_path(own_org), host: 'elsewhere.example.org')).to eq(200)
    end
  end

  context 'with both gates off' do
    before { configure_admin!(allowed_hosts: ['*']) }

    it 'reads another organization from any host and network' do
      expect(api(:get, org_path(other_org), host: 'elsewhere.example.org')).to eq(200)
    end
  end
end

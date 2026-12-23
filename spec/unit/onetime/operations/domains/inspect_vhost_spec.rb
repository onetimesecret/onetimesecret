# frozen_string_literal: true

require 'spec_helper'
require 'onetime/operations/domains/inspect_vhost'

RSpec.describe Onetime::Operations::Domains::InspectVhost, :datastore do
  let(:name) { "orphan-#{SecureRandom.hex(6)}.example.com" }
  let(:audit) { Onetime::ColonelAuditEvent }
  let(:client) { class_double(Onetime::DomainValidation::ApproximatedClient) }
  let(:features) { class_double(Onetime::DomainValidation::Features, api_key: 'spec', vhost_target: 'app.example.com') }
  let(:evidence) { instance_double(Onetime::Chores::RemoveOrphanedApproximatedVhosts, dns_evidence: :moved) }
  let(:detail) { { 'hostname' => name, 'vhost_id' => 741, 'create_status' => 201 } }
  let(:event) { { 'id' => 'sample', 'verb' => described_class::VERB, 'detail' => detail } }
  let(:host) do
    {
      'id' => 741, 'incoming_address' => name, 'target_address' => 'app.example.com', 'target_ports' => '443',
      'status' => 'DNS_INCORRECT', 'apx_hit' => false, 'is_resolving' => false, 'has_ssl' => false,
      'last_monitored_unix' => OT.now.to_i,
    }
  end
  let(:response) { double(code: 200, parsed_response: { 'data' => host }) }

  before do
    allow(audit).to receive(:recent_security).and_return([event])
    allow(client).to receive(:get_vhost_by_incoming_address).with('spec', name).and_return(response)
    expect(client).not_to receive(:delete_vhost)
  end

  def inspect_host
    described_class.new(event_id: 'sample', client: client, features: features, evidence: evidence).call
  end

  it 'reports a matching, idle host for manual review even without a local domain record' do
    expect(inspect_host).to eq(:manual_review)
  end

  context 'when the provider echoes an internationalized domain' do
    let(:name) { 'xn--bcher-kva.example.com' }
    let(:domain) { double(display_domain: 'bücher.example.com', extid: 'cd_example') }

    ['bücher.example.com', 'xn--bcher-kva.example.com'].each do |echo|
      it "matches #{echo} at both creation and inspection", :aggregate_failures do
        allow(audit).to receive(:record_security)
        host['incoming_address'] = echo
        described_class.record_lease_loss(domain, approximated_status: 201, data: host)
        expect(audit).to have_received(:record_security).with(hash_including(
          detail: hash_including(hostname: name, vhost_id: 741)
        ))
        expect(inspect_host).to eq(:manual_review)
      end
    end

    [nil, ['bücher.example.com'], 'ｂücher.example.com', 'bücher.example.net'].each do |echo|
      it "refuses an absent, malformed, lossy or different name (#{echo.inspect})" do
        allow(audit).to receive(:record_security)
        host['incoming_address'] = echo
        described_class.record_lease_loss(domain, approximated_status: 201, data: host)
        expect(audit).to have_received(:record_security).with(hash_including(detail: hash_including(vhost_id: nil)))
        expect(inspect_host).to eq(:identity_mismatch)
      end
    end
  end

  it 'refuses an unrelated event, a pre-existing host and an absent ID before asking the provider' do
    event['verb'] = 'another.event'
    expect(inspect_host).to eq(:unknown_event)
    event['verb'] = described_class::VERB
    detail['create_status'] = 200
    expect(inspect_host).to eq(:unconfirmed_creation)
    detail.update('create_status' => 201, 'vhost_id' => nil)
    expect(inspect_host).to eq(:invalid_receipt)
    expect(client).not_to have_received(:get_vhost_by_incoming_address)
  end

  it 'detects a busy name without querying the provider' do
    lock  = Onetime::CustomDomain.vhost_lock(name)
    token = lock.acquire(ttl: 10)
    expect(inspect_host).to eq(:busy)
    expect(client).not_to have_received(:get_vhost_by_incoming_address)
  ensure
    lock.release(token) if token
  end

  it 'detects a registration during the provider read and skips subsequent reads' do
    org = Onetime::Organization.new(display_name: name).tap(&:save)
    replacement = nil
    allow(client).to receive(:get_vhost_by_incoming_address) do
      replacement = Onetime::CustomDomain.create!(name, org.objid)
      response
    end
    expect(inspect_host).to eq(:registered)
    expect(inspect_host).to eq(:registered)
    expect(client).to have_received(:get_vhost_by_incoming_address).once
  ensure
    replacement&.destroy!
    org&.destroy!
  end

  { 'id' => 742, 'incoming_address' => 'replacement.example.com', 'target_address' => 'elsewhere.example.com',
    'target_ports' => '80' }.each do |field, value|
    it "refuses a different #{field}" do
      host[field] = value
      expect(inspect_host).to eq(:identity_mismatch)
    end
  end

  { 'apx_hit' => true, 'is_resolving' => true, 'has_ssl' => nil, 'last_monitored_unix' => 0,
    'status' => 'ACTIVE_SSL_PROXIED' }.each do |field, value|
    it "rejects activity or incomplete monitoring evidence from #{field}" do
      host[field] = value
      expect(inspect_host).to eq(:active_or_uncertain)
    end
  end

  it 'refuses a failed lookup, including a by-name 404, and malformed responses' do
    allow(client).to receive(:get_vhost_by_incoming_address).and_raise(HTTParty::ResponseError, 'not found')
    expect(inspect_host).to eq(:indeterminate)
    allow(client).to receive(:get_vhost_by_incoming_address).and_return(double(code: 200, parsed_response: {}))
    expect(inspect_host).to eq(:indeterminate)
  end

  it 'requires DNS evidence of a move' do
    allow(evidence).to receive(:dns_evidence).and_return(:indeterminate, :on_approximated, :taken_over)
    3.times { expect(inspect_host).to eq(:dns_uncertain) }
  end
end

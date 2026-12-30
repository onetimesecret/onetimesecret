# apps/api/domains/spec/integration/simple/sender_domain_proof_spec.rb
#
# frozen_string_literal: true

# A mail provider has one identity per sender domain, and hands the same DNS
# records to everybody who names that domain. An organization that uses a
# sender domain therefore proves it with a TXT record of its own
# (CustomDomain::SenderDomainProof).
#
# DNS is a zone in memory and the provider's answer is stubbed. Everything in
# between is real: the two checks as they run with jobs disabled, the
# strategies and the stored config.

require_relative File.join(Onetime::HOME, 'spec', 'integration', 'integration_spec_helper')
require 'onetime/operations/domains/shared_sender_scan'
require 'onetime/operations/domains/transfer'
require 'onetime/operations/validate_sender_domain'
require 'onetime/jobs/publisher'
require 'onetime/jobs/workers/dns_record_check_worker'
require 'onetime/jobs/workers/domain_validation_worker'
require 'onetime/mail/sender_strategies'

RSpec.describe 'Proof of a sender domain', type: :integration do
  before(:all) { Onetime.boot! :test }

  let(:run_id) { SecureRandom.hex(6) }
  let(:sender_domain) { "company-#{run_id}.com" }
  let(:model) { Onetime::CustomDomain::MailerConfig }
  let(:proof) { Onetime::CustomDomain::SenderDomainProof }

  let(:dkim) { { 'type' => 'CNAME', 'name' => "lm._domainkey.#{sender_domain}", 'value' => 'lm.dkim.provider.example' } }

  # The DNS of the sender domain: its owner has set it up for this installation.
  let(:zone) { { [dkim['name'], 'CNAME'] => [dkim['value']] } }
  let(:unanswered) { [] }

  let(:organizations) { [] }
  let(:domains) { [] }

  let(:owner_domain) { add_domain('owner') }
  let(:other_domain) { add_domain('other') }

  before do
    zone_data = zone
    silent    = unanswered
    resolver  = double('resolver', close: nil)
    allow(resolver).to receive(:getresources) do |host, klass|
      raise Resolv::ResolvTimeout if silent.include?(host)

      type = klass == Resolv::DNS::Resource::IN::TXT ? 'TXT' : 'CNAME'
      (zone_data[[host, type]] || []).map do |value|
        type == 'TXT' ? double(strings: [value]) : double(name: value)
      end
    end
    allow(Onetime::DomainValidation::RecordResolver).to receive(:build).and_return(resolver)
    allow_any_instance_of(Onetime::Mail::SenderStrategies::LettermintSenderStrategy)
      .to receive(:check_provider_verification_status)
      .and_return({ verified: true, status: 'verified', message: 'verified', details: {} })
    allow(Onetime::Mail::Mailer).to receive(:provider_credentials).and_return({})
    allow(Onetime::Mail::ProviderRegistry).to receive(:missing_required_credentials).and_return([])
    allow_any_instance_of(Onetime::Operations::ValidateSenderDomain).to receive(:check_dns_rate_limit!).and_return({ remaining: 9 })
    allow(Onetime::Utils::RetryHelper).to receive(:sleep)
  end

  after do
    domains.each do |domain|
      Onetime::CustomDomain.find_by_identifier(domain.identifier)&.destroy!
      model.delete_for_domain!(domain.identifier)
    end
    organizations.each do |org|
      org.domains.delete!
      org.destroy!
    end
  end

  def add_domain(name, organization: nil, display_domain: "#{name}-#{run_id}.example.com")
    organization ||= Onetime::Organization.new(display_name: "#{name} #{run_id}").tap(&:save).tap { |org| organizations << org }
    Onetime::CustomDomain.create!(display_domain, organization.objid).tap { |domain| domains << domain }
  end

  def configure(domain, from_address: "noreply@#{sender_domain}", **)
    model.create!(domain_id: domain.identifier, provider: 'lettermint', from_address: from_address, enabled: true, **)
    config(domain).dns_records.value = [dkim]
    config(domain)
  end

  def config(domain) = model.find_by_domain_id(domain.identifier)

  def publish(record) = (zone[[record['name'], 'TXT']] ||= []) << record['value']

  def transfer(domain, organization)
    Onetime::Operations::Domains::Transfer.new(
      domain: Onetime::CustomDomain.find_by_identifier(domain.identifier), to_org: organization, actor: 'spec', dry_run: false
    ).call
  end

  def run_worker(worker_class, domain)
    delivery = double('delivery', delivery_tag: 1, routing_key: worker_class::QUEUE_NAME, redelivered?: false)
    metadata = double('metadata', message_id: SecureRandom.uuid, headers: nil)
    worker_class.new.work_with_params({ domain_id: domain.identifier, bypass_cache: true }.to_json, delivery, metadata)
  end

  def request_check(domain)
    model.update_for_domain!(domain.identifier) do |stored|
      stored.dns_check_status      = Onetime::Jobs::Workers::JobLifecycle::QUEUED
      stored.provider_check_status = Onetime::Jobs::Workers::JobLifecycle::QUEUED
      stored.dns_verified          = nil
      stored.provider_verified     = nil
      stored.verification_status   = 'pending' unless stored.verified?
    end
  end

  # What "Verify" does (ValidateSenderConfig), with jobs disabled.
  def check(domain)
    request_check(domain)
    Onetime::Jobs::Publisher.enqueue_dns_record_check(domain.identifier)
    Onetime::Jobs::Publisher.enqueue_domain_validation(domain.identifier, bypass_cache: true)
    config(domain).verification_status
  end

  it 'does not verify an organization on the records of the domain owner', :aggregate_failures do
    publish(configure(owner_domain).sender_domain_proof_record)
    configure(other_domain)

    expect(check(owner_domain)).to eq('verified')
    expect(check(other_domain)).to eq('failed')
  end

  it 'does not verify a config whose address moved to a domain set up by its owner', :aggregate_failures do
    publish(configure(owner_domain).sender_domain_proof_record)
    configure(other_domain, from_address: "noreply@different-#{run_id}.com")
    publish(config(other_domain).sender_domain_proof_record)
    expect(check(other_domain)).to eq('verified')

    config(other_domain).update_from_address("noreply@#{sender_domain}")

    expect(check(other_domain)).to eq('failed')
  end

  it 'verifies two organizations on one domain, each with its own record', :aggregate_failures do
    records = [owner_domain, other_domain].map { |domain| configure(domain).sender_domain_proof_record }
    records.each { |record| publish(record) }

    expect(records.map { |record| record['name'] }.uniq).to eq(["_onetime-sender.#{sender_domain}"])
    expect(records.map { |record| record['value'] }.uniq.size).to eq(2)
    expect([check(owner_domain), check(other_domain)]).to eq(%w[verified verified])
  end

  it 'needs one record for several custom domains of an organization' do
    second = add_domain('second', organization: owner_domain.primary_organization)
    publish(configure(owner_domain).sender_domain_proof_record)
    configure(second, from_address: "Hello@#{sender_domain.upcase}")

    expect([check(owner_domain), check(second)]).to eq(%w[verified verified])
  end

  it 'shows the record with the others until it is no longer needed', :aggregate_failures do
    configure(other_domain)
    record = config(other_domain).sender_domain_proof_record

    expect(config(other_domain).required_dns_records).to include(include(record.merge('status' => 'pending')))
    check(other_domain)
    expect(config(other_domain).required_dns_records).to include(include(record.merge('status' => 'failed', 'dns_exists' => false)))
    publish(record)
    check(other_domain)
    shown = config(other_domain).required_dns_records.find { |entry| entry['name'] == record['name'] }
    expect(shown).to include('status' => 'verified', 'value_matches' => true, 'proves_ownership' => true)
    expect(shown).not_to have_key('provider_verified')
  end

  it 'demotes a sender whose record is gone, and not one whose lookup got no answer', :aggregate_failures do
    record = configure(owner_domain).sender_domain_proof_record
    publish(record)
    check(owner_domain)

    unanswered << record['name']
    expect(check(owner_domain)).to eq('verified')

    unanswered.clear
    zone.delete([record['name'], 'TXT'])
    expect(check(owner_domain)).to eq('failed')
    expect(config(owner_domain).sender_domain_proven?).to be(false)
  end

  it 'asks for the proof of the new organization after a transfer', :aggregate_failures do
    publish(configure(owner_domain).sender_domain_proof_record)
    check(owner_domain)
    transfer(owner_domain, other_domain.primary_organization)

    expect(config(owner_domain).sender_domain_proven?).to be(false)
    expect(check(owner_domain)).to eq('failed')
  end

  describe 'the custom domain itself as the sender domain' do
    let(:own) { add_domain('own', display_domain: sender_domain) }

    before { configure(own) }

    def store(**fields)
      domain = Onetime::CustomDomain.find_by_identifier(own.identifier)
      fields.each { |name, value| domain.public_send(:"#{name}=", value) }
      domain.save
    end

    it 'needs no record once the ownership of the custom domain is proven' do
      store(ownership_verified: true, verified_by_override: true)

      expect(check(own)).to eq('verified')
    end

    it 'needs the record while the ownership is not verified' do
      expect(check(own)).to eq('failed')
    end

    # The passthrough strategy verifies each name that is registered.
    it 'needs the record while no check has proven the ownership' do
      store(ownership_verified: true)

      expect(check(own)).to eq('failed')
    end

    it 'needs the record once the ownership is withdrawn', :aggregate_failures do
      store(ownership_verified: true, verified_by_override: true)
      check(own)
      store(ownership_verified: false, verified_by_override: false)

      expect(config(own).sender_domain_proven?).to be(false)
      expect(check(own)).to eq('failed')
    end
  end

  describe 'a sender that was verified before the record existed' do
    before { configure(other_domain, verification_status: 'verified') }

    it 'stays verified through a check, without the record', :aggregate_failures do
      expect(check(other_domain)).to eq('verified')
      expect(config(other_domain).required_dns_records.map { |record| record['name'] }).to eq([dkim['name']])
    end

    it 'needs the record after a definite no' do
      dkim_values = zone.delete([dkim['name'], 'CNAME'])
      check(other_domain)
      zone[[dkim['name'], 'CNAME']] = dkim_values

      expect(check(other_domain)).to eq('failed')
    end

    it 'needs the record after its custom domain changes hands', :aggregate_failures do
      transfer(other_domain, owner_domain.primary_organization)

      expect(config(other_domain).verification_status).to eq('verified')
      expect(check(other_domain)).to eq('failed')
    end

    it 'needs the record after a change of the address' do
      config(other_domain).update_from_address("hello@#{sender_domain}")

      expect(check(other_domain)).to eq('failed')
    end
  end

  it 'verifies through the workers only with the record', :aggregate_failures do
    workers = [Onetime::Jobs::Workers::DnsRecordCheckWorker, Onetime::Jobs::Workers::DomainValidationWorker]
    configure(other_domain)

    request_check(other_domain)
    expect(workers.map { |worker| run_worker(worker, other_domain) }).to eq([:ack, :ack])
    expect(config(other_domain).verification_status).to eq('failed')

    publish(config(other_domain).sender_domain_proof_record)
    request_check(other_domain)
    workers.each { |worker| run_worker(worker, other_domain) }
    expect(config(other_domain).verification_status).to eq('verified')
  end

  # A check reads which records are needed when it starts.
  it 'does not verify on a check that started while no record was needed' do
    configure(other_domain, verification_status: 'verified')
    model.update_for_domain!(other_domain.identifier) { |stored| stored.verification_status = 'failed' }

    _, status = model.record_job_result!(other_domain.identifier, "noreply@#{sender_domain}") do |stored|
      stored.dns_check_status      = 'completed'
      stored.provider_check_status = 'completed'
      stored.dns_verified          = true
      stored.provider_verified     = true
      stored.derive_verification_status
    end

    expect(status).to eq('failed')
  end

  it 'applies to ValidateSenderDomain when it stores the status itself', :aggregate_failures do
    configure(other_domain)
    Onetime::Operations::ValidateSenderDomain.new(mailer_config: config(other_domain), bypass_cache: true).call
    expect(config(other_domain).verification_status).to eq('failed')

    publish(config(other_domain).sender_domain_proof_record)
    Onetime::Operations::ValidateSenderDomain.new(mailer_config: config(other_domain), bypass_cache: true).call
    expect(config(other_domain).verification_status).to eq('verified')
  end

  it 'settles a domain validation that runs without the DNS record check', :aggregate_failures do
    configure(other_domain)
    Onetime::Jobs::Publisher.enqueue_domain_validation(other_domain.identifier, bypass_cache: true)
    expect(config(other_domain).verification_status).to eq('failed')

    publish(config(other_domain).sender_domain_proof_record)
    Onetime::Jobs::Publisher.enqueue_domain_validation(other_domain.identifier, bypass_cache: true)
    expect(config(other_domain).verification_status).to eq('verified')
  end

  describe Onetime::Operations::Domains::SharedSenderScan do
    def group = described_class.new.call.find { |entry| entry.sender_domain == sender_domain }

    it 'lists a sender domain of two organizations and who has proven it', :aggregate_failures do
      publish(configure(owner_domain).sender_domain_proof_record)
      check(owner_domain)
      expect(group).to be_nil

      configure(other_domain, verification_status: 'verified')

      expect(group.installation).to be(false)
      expect(group.senders.to_h { |sender| [sender[:display_domain], sender[:proven]] })
        .to eq(owner_domain.display_domain => true, other_domain.display_domain => false)
    end

    it 'lists a sender domain that the installation sends from' do
      configure(other_domain)
      allow(Onetime::Mail::Mailer).to receive(:from_address).and_return("Support <support@#{sender_domain}>")

      expect(group.installation).to be(true)
    end
  end
end

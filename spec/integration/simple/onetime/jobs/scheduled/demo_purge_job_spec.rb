# spec/integration/simple/onetime/jobs/scheduled/demo_purge_job_spec.rb
#
# frozen_string_literal: true

require_relative '../../../../integration_spec_helper'
require 'onetime/operations/demo_status'

RSpec.describe Onetime::Jobs::Scheduled::DemoPurgeJob, type: :integration do
  let(:demo) { Onetime::DemoMode.from_env('DEMO_MODE' => 'true', 'DEMO_PURGE_INTERVAL' => '90') }
  let(:owner) { Onetime::Customer.new(email: "demo-#{SecureRandom.hex(8)}@example.com").tap(&:save) }
  let(:pairs) { [] }

  before do
    Onetime.boot! :test
    allow(Onetime).to receive(:demo_mode).and_return(demo)
  end

  after do
    pairs.flatten.each { |record| record.destroy! if record.exists? }
    owner.destroy! if owner.exists?
    Familia.dbclient.del(described_class::LAST_SUCCESS)
  end

  def share(lifetime = 3600, **)
    Onetime::Receipt.spawn_pair(owner.objid, lifetime, 'disposable', **).tap { |pair| pairs << pair }
  end

  def ttl(record)
    record.class.dbclient.ttl("#{record.class.prefix}:#{record.identifier}:object")
  end

  it 'caps both records without a scheduler and preserves shorter lifetimes', :aggregate_failures do
    receipt, secret = share
    expect(ttl(receipt)).to be_between(85, 90)
    expect(ttl(secret)).to be_between(85, 90)
    expect(receipt.receipt_ttl).to eq(90)
    expect(secret.lifespan.to_i).to eq(90)
    short, link     = share(20)
    expect(ttl(short)).to be_between(35, 40)
    expect(ttl(link)).to be_between(15, 20)
  end

  it 'protects prior shares and account verification links', :aggregate_failures do
    allow(Onetime).to receive(:demo_mode).and_return(Onetime::DemoMode.from_env({}))
    ordinary = share
    allow(Onetime).to receive(:demo_mode).and_return(demo)
    account  = share(account_mechanics: true, expiration_notifications: false)
    expect(ttl(account.last)).to be > 3000
    described_class.perform
    expect((ordinary + account).map { |record| ttl(record) }).to all(be_positive)
  end

  it 'burns live links and removes receipts and indexes, including earlier burns', :aggregate_failures do
    live, secret = share
    owner.receipts.add(live.identifier, Familia.now.to_f)
    burned, link = share
    link.burned!
    expect(described_class.perform[:removed]).to be >= 2
    expect([live, secret, burned].map { |record| ttl(record) }).to eq([-2, -2, -2])
    expect(owner.receipts.score(live.identifier)).to be_nil
    expect(Onetime::Receipt.expiration_timeline.score(live.identifier)).to be_nil
  end

  context 'with the registered scheduler callback' do
    let(:scheduler) { Rufus::Scheduler.new(frequency: 0.01) }

    before { described_class.schedule(scheduler) }

    after do
      scheduler.shutdown(:kill)
      Familia.dbclient.del(Onetime::Jobs::JobRun.key('demo_purge'))
    end

    it 'removes a guest pair and reports a successful sweep', :aggregate_failures do
      guest = Onetime::Receipt.spawn_pair(nil, 3600, 'guest demo')
      pairs << guest
      scheduler.jobs.first.call
      status = Onetime::Operations::DemoStatus.call
      expect(status).to include(enabled: true, purge_interval: 90, mail_transport: 'disabled', billing_enabled: false)
      expect(status[:last_success_at]).to be_positive
      expect(guest.map { |record| ttl(record) }).to eq([-2, -2])
      expect(described_class.perform).to eq(removed: 0)
    end

    it 'keeps the previous successful timestamp when a sweep fails', :aggregate_failures do
      Familia.dbclient.set(described_class::LAST_SUCCESS, 42)
      allow(Onetime::Receipt).to receive(:dbclient).and_raise(Redis::ConnectionError, 'offline')
      scheduler.jobs.first.call
      expect(Onetime::Jobs::JobRun.read('demo_purge')).to include('last_status' => 'error')
      expect(Onetime::Operations::DemoStatus.call[:last_success_at]).to eq(42)
    end
  end
end

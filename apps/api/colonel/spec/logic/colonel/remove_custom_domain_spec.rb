# apps/api/colonel/spec/logic/colonel/remove_custom_domain_spec.rb
#
# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'colonel/logic'

# The op refuses an apply while provisioning (or another sender identity
# change) holds the domain's sender identity lock. This adapter answers that
# refusal with a conflict, like the customer-facing RemoveDomain.
RSpec.describe ColonelAPI::Logic::Colonel::RemoveCustomDomain do
  let(:colonel) do
    instance_double(
      Onetime::Customer,
      objid: 'cust_colonel',
      extid: 'ur_colonel',
      role: 'colonel',
      account_verified?: true,
      anonymous?: false,
    )
  end

  let(:custom_domain) { instance_double(Onetime::CustomDomain, extid: 'cd_target') }

  let(:op) { double('Operations::Domains::Remove') }

  let(:logic) do
    strategy_result = double(
      'StrategyResult',
      session: {},
      user: colonel,
      auth_method: 'sessionauth',
      metadata: {},
    )
    described_class.new(strategy_result, { 'extid' => 'cd_target', 'dry_run' => 'false' }).tap do |l|
      l.instance_variable_set(:@custom_domain, custom_domain)
    end
  end

  before do
    allow(Onetime::Operations::Domains::Remove).to receive(:new).and_return(op)
  end

  def remove_result(sender_cleanup:, status: :removed, dry_run: false)
    Onetime::Operations::Domains::Remove::Result.new(
      status: status,
      domain_id: 'cd_objid',
      extid: 'cd_target',
      display_domain: 'example.com',
      org_id: 'org_1',
      org_name: 'Acme',
      dry_run: dry_run,
      sender_cleanup: sender_cleanup,
    )
  end

  it 'answers SenderIdentityBusy with a conflict' do
    allow(op).to receive(:call).and_raise(
      Onetime::Operations::Domains::Remove::SenderIdentityBusy, 'Another change is in progress. Try again.'
    )

    expect { logic.process }.to raise_error(OT::FormError) { |ex|
      expect(ex.error_type).to eq(:conflict)
      expect(ex.field).to eq(:extid)
      expect(ex.message).to include('in progress')
    }
    expect(Onetime::Operations::Domains::Remove).to have_received(:new)
      .with(hash_including(domain: custom_domain, dry_run: false))
  end

  # A lost lock means another change to the same domain took over. That is
  # a conflict for the operator to retry or check, not a server fault. The
  # customer-facing RemoveDomain answers it the same way.
  describe 'a lost lock' do
    let(:app_logger) { double('AppLogger', info: nil, warn: nil) }
    let(:lost) do
      Onetime::Operations::SenderIdentityLease::Lost.new(
        'Domain vhost lock lost: lock token no longer belongs to this operation. ' \
        'Operation stopped; provider state may have changed.',
      )
    end

    before do
      allow(logic).to receive(:app_logger).and_return(app_logger)
    end

    it 'answers a lock lost before the record was removed with a conflict' do
      allow(op).to receive(:call).and_raise(lost)

      expect { logic.process }.to raise_error(OT::FormError) { |ex|
        expect([ex.error_type, ex.field, ex.message, ex.details]).to eq([:conflict, :extid, lost.message, nil])
      }
    end

    it 'answers a lock lost after the record was removed with a conflict that says so', :aggregate_failures do
      committed = Onetime::Operations::Domains::Remove::RemovalCommitted.new(
        result: remove_result(sender_cleanup: :deleted), lease_error: lost,
      )
      allow(op).to receive(:call).and_raise(committed)

      expect { logic.process }.to raise_error(OT::FormError) { |ex|
        expect([ex.error_type, ex.field]).to eq([:conflict, :extid])
        expect(ex.message).to start_with('Domain example.com was removed, but Domain vhost lock lost')
        expect(ex.details).to eq(removal_committed: true, lease_lost: true)
      }
      expect(app_logger).to have_received(:warn).with(
        '[RemoveCustomDomain] Domain removal',
        hash_including(domain_display: 'example.com', status: 'removed', removal_committed: true, lease_lost: true),
      )
    end
  end

  # A failed remote cleanup does not undo the removal; the response reports
  # it and the log line is a warning.
  describe 'sender cleanup outcome' do
    let(:app_logger) { double('AppLogger', info: nil, warn: nil) }

    before do
      allow(logic).to receive(:app_logger).and_return(app_logger)
    end

    it 'returns a failed cleanup in details and logs at warn' do
      allow(op).to receive(:call).and_return(remove_result(sender_cleanup: :failed))

      data = logic.process

      expect(data[:record][:deleted]).to be(true)
      expect(data[:details][:sender_cleanup]).to eq('failed')
      expect(app_logger).to have_received(:warn)
        .with('[RemoveCustomDomain] Domain removal', hash_including(sender_cleanup: 'failed', status: 'removed'))
      expect(app_logger).not_to have_received(:info)
    end

    it 'returns a deleted cleanup in details and logs at info' do
      allow(op).to receive(:call).and_return(remove_result(sender_cleanup: :deleted))

      data = logic.process

      expect(data[:details][:sender_cleanup]).to eq('deleted')
      expect(app_logger).to have_received(:info)
        .with('[RemoveCustomDomain] Domain removal', hash_including(sender_cleanup: 'deleted'))
      expect(app_logger).not_to have_received(:warn)
    end

    it 'returns a null cleanup for a dry run' do
      allow(op).to receive(:call).and_return(remove_result(sender_cleanup: nil, status: :planned, dry_run: true))

      expect(logic.process[:details][:sender_cleanup]).to be_nil
    end
  end
end

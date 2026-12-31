# spec/unit/onetime/jobs/scheduled/unverified_expiry_job_spec.rb
#
# frozen_string_literal: true

# The scheduled job that removes accounts which were never verified. The
# removal itself is Auth::Operations::Customers::ExpireUnverified
# (try/unit/auth/operations/expire_unverified_try.rb); this covers what the
# job adds: when it is scheduled, what it hands the operation, and how its
# report reads in the jobs catalog.

require 'spec_helper'
require 'rufus-scheduler'
require 'onetime/jobs/scheduled/heartbeat_job'
require 'onetime/jobs/scheduled/unverified_expiry_job'
require 'auth/operations/customers/expire_unverified'

RSpec.describe Onetime::Jobs::Scheduled::UnverifiedExpiryJob do
  let(:scheduler) { instance_double(Rufus::Scheduler) }
  let(:operation_class) { Auth::Operations::Customers::ExpireUnverified }
  let(:job_config) { {} }
  let(:account_ttl) { 604_800 }
  let(:authentication) { { 'enabled' => true, 'unverified_signups' => { 'account_ttl' => account_ttl } } }

  before do
    allow(OT).to receive(:conf).and_return(
      OT::Config.wrap(
        {
          'jobs' => { 'unverified_expiry' => job_config, 'heartbeat_enabled' => true },
          'site' => { 'authentication' => authentication },
        },
      ),
    )
  end

  def result_with(*statuses, adopted: 0)
    operation_class::Result.new(
      dry_run: false,
      adopted: adopted,
      results: statuses.map { |status| { objid: 'objid', extid: 'ur_x', status: status } },
    )
  end

  context 'when authentication is disabled' do
    # Config.after_load sets each authentication child to false.
    let(:authentication) { { 'enabled' => false, 'unverified_signups' => false } }

    it 'skips expiry and lets the next job register' do
      allow(scheduler).to receive(:every).with('1m', first_in: '5s')

      described_class.schedule(scheduler)
      Onetime::Jobs::Scheduled::HeartbeatJob.schedule(scheduler)

      expect(scheduler).to have_received(:every).once
    end

    it 'skips direct execution without starting a purge', :aggregate_failures do
      allow(operation_class).to receive(:new)

      expect(described_class.perform).to eq(skipped: true)
      expect(operation_class).not_to have_received(:new)
    end
  end

  describe '.schedule' do
    it 'registers an hourly job that does not overlap itself' do
      expect(scheduler).to receive(:every).with('1h', overlap: false)
      described_class.schedule(scheduler)
    end

    context 'with a configured interval' do
      let(:job_config) { { 'check_interval' => '15m' } }

      it 'uses it' do
        expect(scheduler).to receive(:every).with('15m', overlap: false)
        described_class.schedule(scheduler)
      end
    end

    context 'when the job is turned off' do
      let(:job_config) { { 'enabled' => false } }

      it 'registers nothing' do
        expect(scheduler).not_to receive(:every)
        described_class.schedule(scheduler)
      end
    end

    context 'when account_ttl is 0' do
      let(:account_ttl) { 0 }

      it 'registers nothing' do
        expect(scheduler).not_to receive(:every)
        described_class.schedule(scheduler)
      end
    end
  end

  describe '.perform' do
    it 'runs the operation live with the default batch size and reports the counts' do
      operation = instance_double(operation_class, call: result_with(:expired, :expired, :verified, :cancelled, :gone, adopted: 3))
      expect(operation_class).to receive(:new).with(dry_run: false, limit: 100).and_return(operation)

      expect(described_class.perform).to eq(expired: 2, deferred: 0, kept: 2, adopted: 3)
    end

    context 'with a configured batch size' do
      let(:job_config) { { 'batch_size' => 25 } }

      it 'hands it to the operation' do
        operation = instance_double(operation_class, call: result_with)
        expect(operation_class).to receive(:new).with(dry_run: false, limit: 25).and_return(operation)

        described_class.perform
      end
    end

    context 'when account_ttl is 0' do
      let(:account_ttl) { 0 }

      it 'skips without running the operation' do
        expect(operation_class).not_to receive(:new)

        expect(described_class.perform).to eq(skipped: true)
      end
    end

    it 'skips, and removes nothing, while the auth mode is not settled' do
      operation = instance_double(operation_class)
      allow(operation).to receive(:call).and_raise(operation_class::AuthModeError, operation_class::AUTH_MODE_MESSAGE)
      allow(operation_class).to receive(:new).and_return(operation)

      expect(described_class.perform).to eq(skipped: true)
    end

    it 'lets an auth database error reach the scheduler, which records the run as failed' do
      operation = instance_double(operation_class)
      allow(operation).to receive(:call).and_raise(Sequel::DatabaseConnectionError, 'connection refused')
      allow(operation_class).to receive(:new).and_return(operation)

      expect { described_class.perform }.to raise_error(Sequel::DatabaseConnectionError)
    end
  end

  describe 'the recorded outcome' do
    it 'is partial when a record could not be removed' do
      status, error = described_class.send(:run_outcome, { expired: 1, deferred: 2, kept: 0, adopted: 0 })

      expect(status).to eq('partial')
      expect(error).to eq('2 unverified account(s) could not be removed')
    end

    it 'is success when every due record was settled' do
      expect(described_class.send(:run_outcome, { expired: 3, deferred: 0, kept: 1, adopted: 0 })).to eq(['success', nil])
    end

    it 'is skipped when the run did nothing' do
      expect(described_class.send(:run_outcome, { skipped: true })).to eq(['skipped', nil])
    end
  end
end

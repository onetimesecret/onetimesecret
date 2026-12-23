# frozen_string_literal: true

require 'delegate'

require 'spec_helper'
require 'onetime/operations/domains/teardown'
require 'onetime/operations/domains/transfer'
require 'onetime/operations/domains/repair'
require 'onetime/operations/domains/create'
require 'onetime/operations/provision_sender_domain'

RSpec.describe Onetime::Operations::Domains::Teardown do
  describe 'teardown contract' do
    let(:mailer_config) { double('MailerConfig') }
    let(:domain) do
      instance_double(Onetime::CustomDomain,
        identifier: 'domain123', display_domain: 'example.com',
        mailer_config: mailer_config, stored_state_for_org: :stored,
        mark_removal_started: true, clear_removal_mark: nil, destroy!: true)
    end
    let(:strategy) { double('Strategy', delete_vhost: { message: 'deleted' }) }
    let(:sender_result) do
      Onetime::Operations::DeleteSenderDomain::Result.new(success: true, message: 'deleted', error: nil, outcome: :deleted)
    end
    let(:sender_op) { double('DeleteSenderDomain', call: sender_result) }
    let(:lock) do
      double('Familia::Lock', acquire: 'lock-token', release: true,
        dbkey: 'sender-identity-lock', dbclient: double('Redis', eval: 1))
    end
    let(:name_lock) do
      double('Familia::Lock', acquire: 'name-token', release: true,
        dbkey: 'domain-vhost-lock', dbclient: double('Redis', eval: 1))
    end

    before do
      allow(Onetime::CustomDomain::MailerConfig).to receive(:sender_identity_lock)
        .with('domain123').and_return(lock)
      allow(Onetime::CustomDomain).to receive(:vhost_lock).with('example.com').and_return(name_lock)
      allow(Onetime::DomainValidation::Strategy).to receive(:for_config).and_return(strategy)
      allow(Onetime::Operations::DeleteSenderDomain).to receive(:new).and_return(sender_op)
      allow(Onetime::CustomDomain).to receive(:other_record_for_name).with(domain).and_return(nil)
    end

    it 'holds the lease across vhost, sender, and destroy, checking ownership between steps' do
      calls = []
      allow(lock).to receive(:acquire) { calls << :acquire; 'lock-token' }
      allow(lock.dbclient).to receive(:eval) { calls << :check; 1 }
      allow(name_lock).to receive(:acquire) { calls << :name_acquire; 'name-token' }
      allow(name_lock.dbclient).to receive(:eval) { calls << :name_check; 1 }
      allow(strategy).to receive(:delete_vhost) { calls << :vhost; { message: 'deleted' } }
      allow(sender_op).to receive(:call) { calls << :sender; sender_result }
      allow(domain).to receive(:mark_removal_started) { calls << :mark; true }
      allow(domain).to receive(:destroy!) { calls << :destroy }
      allow(lock).to receive(:release) { calls << :release }
      allow(name_lock).to receive(:release) { calls << :name_release }

      result = described_class.new(domain: domain).call

      expect(result).to eq(described_class::Result.new(removal_committed: true, lease_error: nil, sender_cleanup: :deleted))
      expect(Onetime::Operations::DeleteSenderDomain).to have_received(:new).with(mailer_config: mailer_config)
      expect(strategy).to have_received(:delete_vhost).with(domain)
      expect(lock).to have_received(:acquire).with(ttl: 60)
      expect(lock).to have_received(:release).with('lock-token')
      expect(calls).to eq([:acquire, :check, :name_acquire, :name_check,
                           :vhost, :check, :name_check, :sender, :check, :name_check,
                           :mark, :destroy, :name_check, :name_release, :check, :release])
      expect(domain).not_to have_received(:clear_removal_mark)
    end

    it 'leaves the provider vhost in place with keep_vhost and still tears down the rest' do
      result = described_class.new(domain: domain, keep_vhost: true).call

      expect(result).to eq(described_class::Result.new(removal_committed: true, lease_error: nil, sender_cleanup: :deleted, vhost_kept: true))
      expect(strategy).not_to have_received(:delete_vhost)
      expect(sender_op).to have_received(:call)
      expect(domain).to have_received(:destroy!)
    end

    [false, true].each do |keep_vhost|
      it "preserves the remote sender while destroying the record (keep_vhost: #{keep_vhost})" do
        result = described_class.new(domain: domain, keep_vhost: keep_vhost, keep_sender_identity: true).call

        expect(result.removal_committed).to be true
        expect(result.sender_cleanup).to eq(:kept)
        expect(Onetime::Operations::DeleteSenderDomain).not_to have_received(:new)
        expect(sender_op).not_to have_received(:call)
        expect(domain).to have_received(:destroy!).once
        if keep_vhost
          expect(strategy).not_to have_received(:delete_vhost)
        else
          expect(strategy).to have_received(:delete_vhost).with(domain)
        end
        expect(lock).to have_received(:release).with('lock-token')
      end
    end

    context 'without a mailer config' do
      let(:mailer_config) { nil }
      let(:sender_result) do
        Onetime::Operations::DeleteSenderDomain::Result.new(
          success: true, message: 'skipped: no mailer config', error: nil, outcome: :skipped,
        )
      end

      it 'passes nil to sender teardown and still commits destruction' do
        result = described_class.new(domain: domain).call

        expect(Onetime::Operations::DeleteSenderDomain).to have_received(:new).with(mailer_config: nil)
        expect(sender_op).to have_received(:call).once
        expect(domain).to have_received(:destroy!).once
        expect(result).to eq(described_class::Result.new(removal_committed: true, lease_error: nil, sender_cleanup: :skipped))
      end
    end

    it 'reports local commitment and the failed sender cleanup when cleanup returns a failure' do
      allow(sender_op).to receive(:call).and_return(
        Onetime::Operations::DeleteSenderDomain::Result.new(success: false, message: nil, error: 'provider unavailable', outcome: :failed)
      )

      result = described_class.new(domain: domain).call

      expect(domain).to have_received(:destroy!).once
      expect(result).to eq(described_class::Result.new(removal_committed: true, lease_error: nil, sender_cleanup: :failed))
    end

    it 'reports an absent sender identity as absent, not deleted' do
      allow(sender_op).to receive(:call).and_return(
        Onetime::Operations::DeleteSenderDomain::Result.new(success: true, message: 'already absent', error: nil, outcome: :absent)
      )

      expect(described_class.new(domain: domain).call.sender_cleanup).to eq(:absent)
    end

    it 'raises Busy naming the domain before any teardown on contention' do
      allow(lock).to receive(:acquire).and_return(false)

      expect { described_class.new(domain: domain).call }
        .to raise_error(described_class::Busy) { |error| expect(error.message).to include('example.com') }

      expect(strategy).not_to have_received(:delete_vhost)
      expect(Onetime::Operations::DeleteSenderDomain).not_to have_received(:new)
      expect(domain).not_to have_received(:destroy!)
      expect(lock).not_to have_received(:release)
    end

    it 'refuses teardown while verification has the name lock' do
      allow(name_lock).to receive(:acquire).and_return(false)

      expect { described_class.new(domain: domain).call }.to raise_error(described_class::Busy)

      expect(strategy).not_to have_received(:delete_vhost)
      expect(sender_op).not_to have_received(:call)
      expect(domain).not_to have_received(:destroy!)
      expect(lock).to have_received(:release).with('lock-token')
    end

    it 'stops before vhost teardown if the first ownership check fails' do
      allow(lock.dbclient).to receive(:eval).and_return(0)

      expect { described_class.new(domain: domain).call }
        .to raise_error(Onetime::Operations::SenderIdentityLease::Lost)

      expect(strategy).not_to have_received(:delete_vhost)
      expect(sender_op).not_to have_received(:call)
      expect(domain).not_to have_received(:destroy!)
      expect(lock).to have_received(:release).with('lock-token')
    end

    [:vhost, :sender].each do |phase|
      [0, IOError.new('renewal unavailable')].each do |failure|
        it "stops after #{phase} on #{failure.inspect}, retaining the record" do
          lose_lease = proc do
            if failure.is_a?(Exception)
              allow(lock.dbclient).to receive(:eval).and_raise(failure)
            else
              allow(lock.dbclient).to receive(:eval).and_return(failure)
            end
            phase == :vhost ? { message: 'done' } : sender_result
          end
          if phase == :vhost
            allow(strategy).to receive(:delete_vhost, &lose_lease)
          else
            allow(sender_op).to receive(:call, &lose_lease)
          end

          expect { described_class.new(domain: domain).call }
            .to raise_error(Onetime::Operations::SenderIdentityLease::Lost)

          expect(sender_op).not_to have_received(:call) if phase == :vhost
          expect(domain).not_to have_received(:destroy!)
          expect(lock).to have_received(:release).with('lock-token')
        end
      end
    end

    [HTTParty::ResponseError, Timeout::Error, Errno::ECONNREFUSED].each do |error_class|
      it "continues sender teardown and destruction after vhost #{error_class}" do
        allow(strategy).to receive(:delete_vhost).and_raise(error_class, 'provider unavailable')

        result = described_class.new(domain: domain).call

        expect(result.removal_committed).to be true
        expect(result.lease_error).to be_nil
        expect(sender_op).to have_received(:call).once
        expect(domain).to have_received(:destroy!).once
      end
    end

    [:vhost, :sender, :destroy].each do |phase|
      [RuntimeError, Onetime::Operations::SenderIdentityLease::Lost].each do |error_class|
        it "propagates #{error_class} unchanged from #{phase}, without claiming commitment" do
          error = error_class.new('operation failed')
          target, method = case phase
                           when :vhost then [strategy, :delete_vhost]
                           when :sender then [sender_op, :call]
                           else [domain, :destroy!]
                           end
          allow(target).to receive(method).and_raise(error)

          expect { described_class.new(domain: domain).call }.to raise_error { |ex| expect(ex).to equal(error) }

          expect(sender_op).not_to have_received(:call) if phase == :vhost
          expect(domain).not_to have_received(:destroy!) unless phase == :destroy
          expect(lock).to have_received(:release).with('lock-token')
        end
      end
    end

    # The mark is the removal's first write to the record. When it does not
    # go through, nothing is deleted.
    it 'raises Busy without deleting when the record kept changing while it was marked', :aggregate_failures do
      allow(domain).to receive(:mark_removal_started).and_raise(Familia::OptimisticLockError, 'changed during 3 attempts')

      expect { described_class.new(domain: domain).call }.to raise_error(described_class::Busy, /example\.com .*Try again/)
      expect(domain).not_to have_received(:destroy!)
      expect(name_lock).to have_received(:release).with('name-token')
    end

    it 'raises the delete error when taking the mark back fails too' do
      error = Redis::CannotConnectError.new('delete failed')
      allow(domain).to receive(:destroy!).and_raise(error)
      allow(domain).to receive(:clear_removal_mark).and_raise(Redis::CannotConnectError, 'mark not taken back')

      expect { described_class.new(domain: domain).call }.to raise_error { |ex| expect(ex).to equal(error) }
    end

    it 'returns the final lease loss only after destroy has returned' do
      error = Onetime::Operations::SenderIdentityLease::Lost.new('lock lost after destroy')
      lease = instance_double(Onetime::Operations::SenderIdentityLease, acquire: true, check!: nil)
      allow(Onetime::Operations::SenderIdentityLease).to receive(:new).and_call_original
      allow(Onetime::Operations::SenderIdentityLease).to receive(:new).with(lock).and_return(lease)
      allow(lease).to receive(:protect) do |&block|
        block.call(lease)
        raise error
      end

      result = described_class.new(domain: domain).call

      expect(domain).to have_received(:destroy!).once
      expect(result.removal_committed).to be true
      expect(result.lease_error).to equal(error)
    end

    it 'does not capture unexpected errors after destroy has returned' do
      error = IOError.new('unexpected finalization error')
      lease = instance_double(Onetime::Operations::SenderIdentityLease, acquire: true, check!: nil)
      allow(Onetime::Operations::SenderIdentityLease).to receive(:new).and_call_original
      allow(Onetime::Operations::SenderIdentityLease).to receive(:new).with(lock).and_return(lease)
      allow(lease).to receive(:protect) do |&block|
        block.call(lease)
        raise error
      end

      expect { described_class.new(domain: domain).call }.to raise_error { |ex| expect(ex).to equal(error) }
      expect(domain).to have_received(:destroy!).once
    end
  end

  describe 'real datastore', :datastore do
    before do
      @records = []
    end

    after do
      @records.each { |record| record.destroy! if record.exists? }
    end

    def create_domain(fqdn, org_id)
      Onetime::CustomDomain.create!(fqdn, org_id).tap { |record| @records << record }
    end

    def unique_fqdn(prefix)
      "#{prefix}-#{SecureRandom.hex(4)}.example.com"
    end

    it 'refuses a stale teardown after the domain moves to another organization' do
      source = Onetime::Organization.new(display_name: 'Teardown source').tap(&:save)
      target = Onetime::Organization.new(display_name: 'Teardown target').tap(&:save)
      domain = create_domain(unique_fqdn('moved-before-remove'), source.objid)
      stale  = Onetime::CustomDomain.find_by_identifier(domain.identifier)
      vhost  = spy('vhost strategy')
      allow(Onetime::DomainValidation::Strategy).to receive(:for_config).and_return(vhost)

      Onetime::Operations::Domains::Transfer.new(
        domain: domain, to_org: target, actor: 'spec', dry_run: false,
      ).call

      expect { described_class.new(domain: stale).call }.to raise_error(Onetime::RecordNotFound)
      expect(vhost).not_to have_received(:delete_vhost)
      expect(Onetime::CustomDomain.find_by_identifier(domain.identifier).org_id).to eq(target.objid)
    ensure
      Onetime::CustomDomain.find_by_identifier(domain.identifier)&.destroy! if domain
      source&.destroy! if source&.exists?
      target&.destroy! if target&.exists?
    end

    it 'does not transfer a domain while teardown deletes its provider state' do
      source = Onetime::Organization.new(display_name: 'Teardown source').tap(&:save)
      target = Onetime::Organization.new(display_name: 'Teardown target').tap(&:save)
      domain = create_domain(unique_fqdn('moved-during-remove'), source.objid)
      vhost  = double('vhost strategy')
      transferred = false
      allow(vhost).to receive(:delete_vhost) do
        begin
          result = Onetime::Operations::Domains::Transfer.new(
            domain: Onetime::CustomDomain.find_by_identifier(domain.identifier),
            to_org: target, actor: 'spec', dry_run: false,
          ).call
          transferred = result.status == :transferred
        rescue Onetime::Problem
          # A competing transfer is refused while teardown has the name lock.
        end
        { deleted: true }
      end
      allow(Onetime::DomainValidation::Strategy).to receive(:for_config).and_return(vhost)
      sender_result = Onetime::Operations::DeleteSenderDomain::Result.new(
        success: true, message: 'skipped', error: nil, outcome: :skipped,
      )
      allow(Onetime::Operations::DeleteSenderDomain).to receive(:new)
        .and_return(double('sender cleanup', call: sender_result))

      expect(described_class.new(domain: domain).call.removal_committed).to be(true)
      expect(transferred).to be(false)
      expect(target.domains.members).not_to include(domain.identifier)
    ensure
      Onetime::CustomDomain.find_by_identifier(domain.identifier)&.destroy! if domain
      source&.destroy! if source&.exists?
      target&.destroy! if target&.exists?
    end

    # The hash field the removal writes on the record before it deletes
    # anything (CustomDomain#mark_removal_started), as stored.
    def removal_mark(domain_id)
      Onetime::CustomDomain.dbclient.hget(Onetime::CustomDomain.dbkey(domain_id), 'removal_started_at')
    end

    # Names the record as well as the domain: two records can be stored under
    # one name, and a command given the name may find the other one.
    def being_removed(name, domain_id)
      "#{name} is being removed (record #{domain_id}). If the removal stopped, " \
        'bin/ots domains doctor --all prints the command that finishes it.'
    end

    # Teardown checks its name lock a last time and then removes the record
    # (CustomDomain#destroy!, several transactions, none of which checks the
    # lock). The lock lasts 60 seconds: a removal that stalls for longer
    # between the two no longer has it, and another change can take it and
    # move the record the removal then deletes. The removal marks the record
    # first, in a write that needs the lock (mark_removal_started), and a
    # marked record does not change organization.
    it 'refuses a transfer of a record whose removal has started and lost its name lock', :aggregate_failures do
      source = Onetime::Organization.new(display_name: 'Teardown source').tap(&:save)
      target = Onetime::Organization.new(display_name: 'Teardown target').tap(&:save)
      name   = unique_fqdn('moved-after-lock-loss')
      domain = create_domain(name, source.objid)
      moved  = nil
      domain_id = domain.identifier
      allow(Onetime::DomainValidation::Strategy).to receive(:for_config).and_return(double('vhost strategy', delete_vhost: { deleted: true }))
      sender_result = Onetime::Operations::DeleteSenderDomain::Result.new(
        success: true, message: 'skipped', error: nil, outcome: :skipped,
      )
      allow(Onetime::Operations::DeleteSenderDomain).to receive(:new)
        .and_return(double('sender cleanup', call: sender_result))
      allow(domain).to receive(:destroy!).and_wrap_original do |original|
        lock  = Onetime::CustomDomain.vhost_lock(name)
        lock.dbclient.del(lock.dbkey)
        moved = begin
          Onetime::Operations::Domains::Transfer.new(
            domain: Onetime::CustomDomain.find_by_identifier(domain.identifier),
            to_org: target, actor: 'spec', dry_run: false,
          ).call.status
        rescue Onetime::Problem => ex
          ex.message
        end
        original.call
      end

      result = described_class.new(domain: domain).call

      expect([result.removal_committed, moved])
        .to eq([true, being_removed(name, domain_id)])
      expect([Onetime::CustomDomain.find_by_identifier(domain_id), target.domains.members]).to eq([nil, []])
    ensure
      Onetime::CustomDomain.find_by_identifier(domain.identifier)&.destroy! if domain
      source&.destroy! if source&.exists?
      target&.destroy! if target&.exists?
    end

    # The provider keys a virtual host by name. Two records can be stored
    # under one name, or under its Unicode and A-label spellings, and the
    # virtual host then serves the one that stays.
    context 'with another record of the same name' do
      include LegacyCustomDomainRecords

      let(:suffix) { SecureRandom.hex(4) }
      let(:name) { "bücher-#{suffix}.com" }
      let(:other_name) { name }
      let(:vhost) { double('vhost strategy', delete_vhost: { deleted: true }) }
      let(:index) { Onetime::CustomDomain.display_domain_index }
      # Written last, so the index entry of a shared spelling names it.
      let!(:removed_id) { write_legacy_custom_domain(name, org_id: "org-a-#{suffix}") }
      let!(:other_id) { write_legacy_custom_domain(other_name, org_id: "org-b-#{suffix}") }

      before { allow(Onetime::DomainValidation::Strategy).to receive(:for_config).and_return(vhost) }

      after do
        remove_legacy_custom_domain(removed_id, name)
        remove_legacy_custom_domain(other_id, other_name)
      end

      def remove(domain_id)
        described_class.new(domain: Onetime::CustomDomain.find_by_identifier(domain_id)).call
      end

      def stored?(domain_id)
        !Onetime::CustomDomain.find_by_identifier(domain_id).nil?
      end

      it 'leaves the virtual host and says so', :aggregate_failures do
        expect(remove(removed_id)).to have_attributes(removal_committed: true, vhost_kept: true)
        expect(vhost).not_to have_received(:delete_vhost)
        expect([stored?(removed_id), stored?(other_id)]).to eq([false, true])
      end

      it 'deletes it with the last of them', :aggregate_failures do
        remove(removed_id)

        expect(remove(other_id).vhost_kept).to be(false)
        expect(vhost).to have_received(:delete_vhost).once
      end

      # The entry of a record that is gone, or that is stored under another
      # name, does not say that the name is in use.
      it 'deletes it when the index entry names a record that is gone', :aggregate_failures do
        Onetime::CustomDomain.dbclient.del(Onetime::CustomDomain.dbkey(other_id))

        expect(remove(removed_id).vhost_kept).to be(false)
        expect(vhost).to have_received(:delete_vhost).once
      end

      it 'deletes it when the index entry names a record of another name', :aggregate_failures do
        Onetime::CustomDomain.dbclient.hset(Onetime::CustomDomain.dbkey(other_id), 'display_domain', %("other-#{suffix}.com"))

        expect(remove(removed_id).vhost_kept).to be(false)
        expect(vhost).to have_received(:delete_vhost).once
      end

      it 'removes nothing when the name cannot be looked up', :aggregate_failures do
        domain = Onetime::CustomDomain.find_by_identifier(removed_id)
        allow(Onetime::CustomDomain).to receive(:other_record_for_name).and_raise(Redis::CannotConnectError)

        expect { described_class.new(domain: domain).call }.to raise_error(Redis::CannotConnectError)
        expect(vhost).not_to have_received(:delete_vhost)
        expect(stored?(removed_id)).to be(true)
      end

      context 'when it is stored under the A-label spelling' do
        let(:other_name) { Onetime::CustomDomain.ascii_display_domain(name) }

        it 'leaves the virtual host, whichever of the two is removed', :aggregate_failures do
          expect(Onetime::CustomDomain.other_record_for_name(Onetime::CustomDomain.find_by_identifier(other_id)).identifier).to eq(removed_id)
          expect(remove(removed_id).vhost_kept).to be(true)
          expect(vhost).not_to have_received(:delete_vhost)
        end
      end
    end

    # Domains::Repair lists a record in the organization it belongs to when
    # the listing is missing. The listing is another key than the record, so
    # one added while a removal deletes the record would name a domain that
    # is gone.
    context 'with a record its own organization does not list' do
      include ConcurrentConfigWriterHelpers

      let(:owner) { Onetime::Organization.new(display_name: 'Teardown relist').tap(&:save) }
      let(:name) { unique_fqdn('relist') }
      let(:domain) { create_domain(name, owner.objid) }
      let(:domain_id) { domain.identifier }

      before { owner.remove_domain(domain) }

      after do
        owner.domains.delete!
        Onetime::CustomDomain.find_by_identifier(domain_id)&.destroy!
        owner.destroy!
      end

      def relist(copy)
        Onetime::Operations::Domains::Repair.new(domain: copy, actor: 'spec', dry_run: false).call.status
      end

      it 'lists the record again', :aggregate_failures do
        expect(relist(Onetime::CustomDomain.find_by_identifier(domain_id))).to eq(:repaired)
        expect(owner.domains.members).to eq([domain_id])
        expect(domain.organization_instances.map(&:objid)).to eq([owner.objid])
      end

      it 'does not list it once its removal has started', :aggregate_failures do
        copy = Onetime::CustomDomain.find_by_identifier(domain_id)
        Onetime::CustomDomain.dbclient.hset(domain.dbkey, 'removal_started_at', '1700000000')

        expect { relist(copy) }.to raise_error(Onetime::Problem, being_removed(name, domain_id))
        expect(owner.domains.members).to eq([])
      end

      # organization_instances is the read the repair makes just before its
      # write.
      it 'does not list it when the record is deleted just before the write', :aggregate_failures do
        copy    = Onetime::CustomDomain.find_by_identifier(domain_id)
        removed = false
        allow(copy).to receive(:organization_instances).and_wrap_original do |original|
          original.call.tap do
            as_concurrent_writer { Onetime::CustomDomain.find_by_identifier(domain_id).destroy! } unless removed
            removed = true
          end
        end

        expect { relist(copy) }.to raise_error(Onetime::RecordNotFound)
        expect(owner.domains.members).to eq([])
      end

      it 'asks to try again when the record keeps changing', :aggregate_failures do
        copy = Onetime::CustomDomain.find_by_identifier(domain_id)
        allow(copy).to receive(:organization_instances).and_wrap_original do |original|
          original.call.tap do
            as_concurrent_writer { Onetime::CustomDomain.dbclient.hset(domain.dbkey, 'updated', SecureRandom.random_number(10**9)) }
          end
        end

        expect { relist(copy) }.to raise_error(Onetime::TemporarilyUnavailable)
        expect(owner.domains.members).to eq([])
      end
    end

    # Any other save goes through and leaves the mark as it is: a check that
    # stores its result does not end the removal. A copy loaded while the
    # mark was there does not store it again: the removal may have taken it
    # back since.
    it 'neither removes nor restores the removal mark when a copy is saved', :aggregate_failures do
      source = Onetime::Organization.new(display_name: 'Teardown source').tap(&:save)
      before = create_domain(unique_fqdn('saved-while-marked'), source.objid)
      client = Onetime::CustomDomain.dbclient
      client.hset(before.dbkey, 'removal_started_at', '1700000000')
      after  = Onetime::CustomDomain.find_by_identifier(before.identifier)

      expect([before.save, removal_mark(before.identifier)]).to eq([true, '1700000000'])
      expect(after.removal_started_at).to eq(1_700_000_000)
      client.hdel(before.dbkey, 'removal_started_at')
      expect([after.save, removal_mark(before.identifier)]).to eq([true, nil])
    ensure
      before&.destroy!
      source&.destroy!
    end

    # An adoption writes an organization onto a record that has none
    # (CustomDomain.claim_orphaned_domain, reached from Domains::Repair and
    # Domains::Create). Teardown checks the record once under the name lock
    # and removes it after the provider calls. An adoption that committed in
    # between would be removed with the record, so it takes the same lock.
    context 'with a record that has no organization' do
      include LegacyCustomDomainRecords

      let(:target) { Onetime::Organization.new(display_name: 'Orphan target').tap(&:save) }
      let(:name) { unique_fqdn('orphan-remove') }
      let!(:orphan_id) { write_legacy_custom_domain(name, org_id: nil) }
      let(:vhost) { double('vhost strategy', delete_vhost: { deleted: true }) }
      let(:adoption) { {} }

      before do
        # The unit lane has no connection pool for claim_orphaned_domain's WATCH.
        allow(Onetime).to receive(:with_pinned_dbclient) { |&block| block.call(Familia.dbclient) }
        allow(Onetime::DomainValidation::Strategy).to receive(:for_config).and_return(vhost)
        sender_result = Onetime::Operations::DeleteSenderDomain::Result.new(
          success: true, message: 'skipped', error: nil, outcome: :skipped,
        )
        allow(Onetime::Operations::DeleteSenderDomain).to receive(:new)
          .and_return(double('sender cleanup', call: sender_result))
      end

      after do
        Onetime::CustomDomain.find_by_identifier(orphan_id)&.destroy!
        remove_legacy_custom_domain(orphan_id, name)
        target.destroy! if target.exists?
      end

      def orphan
        Onetime::CustomDomain.find_by_identifier(orphan_id)
      end

      def repair
        Onetime::Operations::Domains::Repair.new(domain: orphan, org: target, actor: 'spec', dry_run: false)
      end

      def create
        Onetime::Operations::Domains::Create.new(domain: name, org: target, actor: 'spec')
      end

      # Runs the adoption from inside the provider call of the teardown.
      def adopt_during_provider_teardown(operation)
        allow(vhost).to receive(:delete_vhost) do
          begin
            adoption[:status] = operation.call.status
          rescue Onetime::Problem => ex
            adoption[:refused] = ex
          end
          { deleted: true }
        end
      end

      # The name lock has a TTL (SenderIdentityLease). An adoption that
      # stalls for longer no longer has the lock when it writes. This runs
      # the block at that point: the adoption has the lock and has not
      # started its write.
      def before_adoption_write(&stall)
        allow(Onetime::CustomDomain).to receive(:refuse_orphan_listed_elsewhere!).and_wrap_original do |original, *args|
          original.call(*args)
          stall.call
        end
      end

      def expire_name_lock
        lock = Onetime::CustomDomain.vhost_lock(name)
        lock.dbclient.del(lock.dbkey)
        lock
      end

      # Runs the block inside the adoption's WATCH: the check of the lock
      # token has passed and the MULTI has not started. From here only the
      # watched lock key can stop the write.
      def after_adoption_lock_check(&change)
        allow(Onetime::CustomDomain).to receive(:assign_watched_orphan).and_wrap_original do |original, *args|
          change.call
          original.call(*args)
        end
      end

      it 'refuses a transfer that would adopt the record after its name lock expired' do
        before_adoption_write { expire_name_lock }
        transfer = Onetime::Operations::Domains::Transfer.new(domain: orphan, to_org: target, actor: 'spec', dry_run: false)

        expect { transfer.call }
          .to raise_error(Onetime::Operations::Domains::Transfer::Busy, /changed during transfer/)
        expect([orphan.org_id.to_s, target.domains.members]).to eq(['', []])
      end

      it 'refuses a transfer that would adopt the record when its name lock expires after the lock check' do
        after_adoption_lock_check { expire_name_lock }
        transfer = Onetime::Operations::Domains::Transfer.new(domain: orphan, to_org: target, actor: 'spec', dry_run: false)

        expect { transfer.call }.to raise_error(Onetime::TemporarilyUnavailable)
        expect([orphan.org_id.to_s, target.domains.members]).to eq(['', []])
      end

      {
        'a repair' => :repair,
        'a create' => :create,
      }.each do |label, operation|
        it "refuses #{label} whose name lock expired after its lock check, before its write" do
          after_adoption_lock_check { expire_name_lock }

          expect { public_send(operation).call }.to raise_error(Onetime::TemporarilyUnavailable)
          expect([orphan.org_id.to_s, target.domains.members]).to eq(['', []])
        end

        it "refuses #{label} whose name lock went to another change after its lock check, and leaves that lock" do
          token = nil
          after_adoption_lock_check { token = expire_name_lock.acquire(ttl: 30) }

          expect { public_send(operation).call }.to raise_error(Onetime::TemporarilyUnavailable)
          expect([orphan.org_id.to_s, target.domains.members, Onetime::CustomDomain.vhost_lock(name).locked?])
            .to eq(['', [], true])
        ensure
          Onetime::CustomDomain.vhost_lock(name).release(token) if token
        end

        it "refuses #{label} whose name lock expired before its write" do
          before_adoption_write { expire_name_lock }

          expect { public_send(operation).call }.to raise_error(Onetime::TemporarilyUnavailable)
          expect([orphan.org_id.to_s, target.domains.members]).to eq(['', []])
        end

        it "refuses #{label} whose name lock went to another change before its write, and leaves that lock" do
          token = nil
          before_adoption_write { token = expire_name_lock.acquire(ttl: 30) }

          expect { public_send(operation).call }.to raise_error(Onetime::TemporarilyUnavailable)
          expect([orphan.org_id.to_s, target.domains.members, Onetime::CustomDomain.vhost_lock(name).locked?])
            .to eq(['', [], true])
        ensure
          Onetime::CustomDomain.vhost_lock(name).release(token) if token
        end

        # The whole sequence: the adoption stalls with the lock, the lock
        # expires, a removal takes it and checks the record, which still has
        # no organization, and the adoption resumes during the removal's
        # provider call. Its write must not go through: the removal deletes
        # the record next.
        it "refuses #{label} that stalled past its name lock and resumes while a removal has the lock" do
          adopting = public_send(operation)
          adopter  = Fiber.new do
            adopting.call.status
          rescue Onetime::Problem => ex
            ex
          end
          before_adoption_write { Fiber.yield if Fiber.current.equal?(adopter) }
          adopter.resume
          expire_name_lock
          outcome = nil
          allow(vhost).to receive(:delete_vhost) do
            outcome = adopter.resume
            { deleted: true }
          end

          result = described_class.new(domain: orphan).call

          expect([result.removal_committed, outcome.class, target.domains.members])
            .to eq([true, Onetime::TemporarilyUnavailable, []])
        end

        it "refuses #{label} that would adopt the record while teardown deletes its provider state" do
          adopt_during_provider_teardown(public_send(operation))

          result = described_class.new(domain: orphan).call

          expect([result.removal_committed, adoption[:status], adoption[:refused].class, target.domains.members])
            .to eq([true, nil, Onetime::TemporarilyUnavailable, []])
        end

        it "refuses #{label} that would adopt the record while another change has the name lock" do
          lock  = Onetime::CustomDomain.vhost_lock(name)
          token = lock.acquire(ttl: 30)

          expect { public_send(operation).call }.to raise_error(Onetime::TemporarilyUnavailable)
          expect(orphan.org_id.to_s).to eq('')
        ensure
          lock.release(token) if token
        end

        it "lets #{label} adopt the record when the name lock is free, and releases the lock" do
          status = public_send(operation).call.status

          expect([status, orphan.org_id, Onetime::CustomDomain.vhost_lock(name).locked?])
            .to eq([operation == :repair ? :repaired : :created, target.objid, false])
        end
      end

      def transfer
        Onetime::Operations::Domains::Transfer.new(domain: orphan, to_org: target, actor: 'spec', dry_run: false)
      end

      # The removal has passed its last lock check and stalls for longer
      # than the name lock lasts. The adoption runs then, with the lock,
      # just before the removal deletes the record.
      def adopt_after_removal_lost_its_lock(removing, operation)
        allow(removing).to receive(:destroy!).and_wrap_original do |original|
          expire_name_lock
          begin
            adoption[:status] = operation.call.status
          rescue Onetime::Problem => ex
            adoption[:refused] = ex.message
          end
          original.call
        end
      end

      {
        'a repair' => :repair,
        'a create' => :create,
        'a transfer' => :transfer,
      }.each do |label, operation|
        it "refuses #{label} that would adopt a record whose removal has started and lost its name lock" do
          removing = orphan
          adopt_after_removal_lost_its_lock(removing, public_send(operation))

          result = described_class.new(domain: removing).call

          expect([result.removal_committed, adoption[:status], adoption[:refused], orphan, target.domains.members])
            .to eq([true, nil, being_removed(name, orphan_id), nil, []])
        end
      end

      # The name lock is gone, or another change has it, when the removal
      # reaches its first write. Nothing is written: the record stays, is
      # not marked, and can still be adopted.
      {
        'expired' => ->(lock) { lock },
        'went to another change' => ->(lock) { lock.tap { |free| free.acquire(ttl: 30) } },
      }.each do |label, change|
        it "removes nothing when its name lock #{label} before its first write", :aggregate_failures do
          removing = orphan
          allow(removing).to receive(:mark_removal_started).and_wrap_original do |original, **options|
            change.call(expire_name_lock)
            original.call(**options)
          end

          expect { described_class.new(domain: removing).call }
            .to raise_error(Onetime::Operations::SenderIdentityLease::Lost)
          expect([orphan.nil?, removal_mark(orphan_id)]).to eq([false, nil])

          expire_name_lock
          expect([repair.call.status, orphan.org_id]).to eq([:repaired, target.objid])
        end
      end

      # The change that took the expired lock has already given the record
      # to an organization when the removal reaches its first write. The
      # removal deletes nothing, and says that it lost its lock: the domain
      # still exists, with another organization.
      {
        'a repair' => :repair,
        'a create' => :create,
        'a transfer' => :transfer,
      }.each do |label, operation|
        it "removes nothing after #{label} adopted the record under its expired name lock", :aggregate_failures do
          removing = orphan
          adopting = public_send(operation)
          allow(removing).to receive(:mark_removal_started).and_wrap_original do |original, **options|
            expire_name_lock
            adoption[:status] = adopting.call.status
            original.call(**options)
          end

          expect { described_class.new(domain: removing).call }
            .to raise_error(Onetime::Operations::SenderIdentityLease::Lost)
          expect(adoption[:status]).to eq({ repair: :repaired, create: :created, transfer: :transferred }.fetch(operation))
          expect([orphan&.org_id, removal_mark(orphan_id), target.domains.members]).to eq([target.objid, nil, [orphan_id]])
        end
      end

      # Nothing took the lock: the record was deleted without it (a direct
      # destroy!). There is no lost lock to report.
      it 'raises RecordNotFound when the record is gone and the name lock is still its own' do
        removing = orphan
        allow(removing).to receive(:mark_removal_started).and_wrap_original do |original, **options|
          orphan.destroy!
          original.call(**options)
        end

        expect { described_class.new(domain: removing).call }.to raise_error(Onetime::RecordNotFound)
      end

      # A removal that fails after its first write takes the mark back while
      # it still has the lock, so the record is left as a failed removal
      # leaves it today.
      it 'takes the mark back when the delete fails', :aggregate_failures do
        removing = orphan
        allow(removing).to receive(:destroy!).and_raise(Redis::CannotConnectError, 'datastore unavailable')

        expect { described_class.new(domain: removing).call }.to raise_error(Redis::CannotConnectError)
        expect([orphan.nil?, removal_mark(orphan_id)]).to eq([false, nil])
        expect(repair.call.status).to eq(:repaired)
      end

      # Without the lock the mark is not this removal's to take back:
      # another change may have acted on it. The failure the caller gets is
      # the delete's, not the lost lock.
      it 'leaves the mark and raises the delete error when the delete fails after the lock is lost', :aggregate_failures do
        removing = orphan
        allow(removing).to receive(:destroy!) do
          expire_name_lock
          raise Redis::CannotConnectError, 'datastore unavailable'
        end

        expect { described_class.new(domain: removing).call }.to raise_error(Redis::CannotConnectError)
        expect(removal_mark(orphan_id)).to match(/\A\d+\z/)
        expect { repair.call }.to raise_error(Onetime::Problem, being_removed(name, orphan_id))
      end

      def leave_mark
        Onetime::CustomDomain.dbclient.hset(Onetime::CustomDomain.dbkey(orphan_id), 'removal_started_at', '1700000000')
      end

      # The process that marked the record stopped before it deleted it.
      # The record stays marked; removing it again finishes the removal.
      it 'removes a record an earlier removal marked and left', :aggregate_failures do
        leave_mark

        expect { repair.call }.to raise_error(Onetime::Problem, being_removed(name, orphan_id))
        expect(described_class.new(domain: orphan).call.removal_committed).to be(true)
        expect([orphan, removal_mark(orphan_id)]).to eq([nil, nil])
      end

      # The process stops at the last point where the record is still stored:
      # the configs, listings and owners entry are gone, the transaction that
      # deletes the record is not executed. `domains remove` finds the record
      # by objid or name and `domains doctor --all` through `instances`. The extid
      # lookup is gone by then, so the HTTP endpoints do not find it.
      it 'finishes a removal whose process stopped just before the record was deleted', :aggregate_failures do
        removing = orphan
        allow(removing).to receive(:remove_from_class_indexes!).and_raise(Interrupt)
        expect { described_class.new(domain: removing).call }.to raise_error(Interrupt)

        found = Onetime::CustomDomain.load_by_display_domain(name)
        expect([found.identifier, removal_mark(orphan_id)]).to match([orphan_id, /\A\d+\z/])
        expect([orphan.identifier, Onetime::CustomDomain.instances.member?(orphan_id)]).to eq([orphan_id, true])

        expect(described_class.new(domain: found).call.removal_committed).to be(true)
        expect([orphan, removal_mark(orphan_id), Onetime::CustomDomain.load_by_display_domain(name)]).to eq([nil, nil, nil])
        expect(Onetime::CustomDomain.instances.member?(orphan_id)).to be(false)
      end

      # The earlier removal may still be running, so a second one that fails
      # does not take its mark back.
      it 'keeps the mark of an earlier removal when its own delete fails', :aggregate_failures do
        leave_mark
        removing = orphan
        allow(removing).to receive(:destroy!).and_raise(Redis::CannotConnectError, 'datastore unavailable')

        expect { described_class.new(domain: removing).call }.to raise_error(Redis::CannotConnectError)
        expect(removal_mark(orphan_id)).to eq('1700000000')
      end

      # The same organization adopted the record first and a removal of it
      # has started since: the second adoption finds the record already in
      # its organization and must not report it as added.
      it 'refuses an adoption by the organization that already has a record being removed' do
        adopting = repair
        repair.call
        leave_mark

        expect { adopting.call }.to raise_error(Onetime::Problem, being_removed(name, orphan_id))
      end

      # A save of a copy that was given an organization in memory
      # (CustomDomain#migrate_to_org!).
      {
        'a full save' => ->(copy, org_id) { copy.tap { copy.org_id = org_id }.save },
        'an atomic_write' => ->(copy, org_id) { copy.atomic_write { copy.org_id = org_id } },
      }.each do |label, write|
        it "refuses #{label} that gives the record an organization once its removal has started", :aggregate_failures do
          copy = orphan
          leave_mark

          expect { write.call(copy, target.objid) }.to raise_error(Onetime::Problem, being_removed(name, orphan_id))
          expect(orphan.org_id.to_s).to eq('')
        end
      end
    end

    # Only a record stored before names were checked can carry a name with
    # no A-label form. Removal and transfer both start by taking the name
    # lock, which must not raise for it.
    context 'with a legacy record whose name has no A-label form' do
      include LegacyCustomDomainRecords

      let(:source) { Onetime::Organization.new(display_name: 'Legacy name source').tap(&:save) }
      let(:target) { Onetime::Organization.new(display_name: 'Legacy name target').tap(&:save) }
      let(:legacy) { [] }
      let(:vhost) { spy('vhost strategy') }

      before do
        allow(Onetime::DomainValidation::Strategy).to receive(:for_config).and_return(vhost)
        sender_result = Onetime::Operations::DeleteSenderDomain::Result.new(
          success: true, message: 'skipped', error: nil, outcome: :skipped,
        )
        allow(Onetime::Operations::DeleteSenderDomain).to receive(:new)
          .and_return(double('sender cleanup', call: sender_result))
      end

      after do
        legacy.each do |id, name|
          Onetime::CustomDomain.find_by_identifier(id)&.destroy!
        rescue StandardError => ex
          warn "[teardown_spec cleanup] #{ex.class}: #{ex.message}"
        ensure
          remove_legacy_custom_domain(id, name)
        end
        [source, target].each { |org| org.destroy! if org.exists? }
      end

      def legacy_domain(name)
        id = write_legacy_custom_domain(name, org_id: source.objid)
        legacy << [id, name]
        Onetime::CustomDomain.find_by_identifier(id)
      end

      {
        'a blank name' => -> { '' },
        'an over-long label' => -> { "#{'a' * 64}-#{SecureRandom.hex(4)}.example.com" },
      }.each do |label, name|
        it "removes a record with #{label}" do
          domain = legacy_domain(name.call)

          result = described_class.new(domain: domain).call

          expect([result.removal_committed, domain.exists?]).to eq([true, false])
        end

        it "transfers a record with #{label}" do
          domain = legacy_domain(name.call)

          result = Onetime::Operations::Domains::Transfer.new(
            domain: domain, to_org: target, actor: 'spec', dry_run: false,
          ).call

          expect([result.status, Onetime::CustomDomain.find_by_identifier(domain.identifier).org_id])
            .to eq([:transferred, target.objid])
        end
      end

      # A hash with no display_domain field is still a stored record of its
      # organization, and removing it is how it gets cleaned up. There is no
      # name to delete at the provider.
      def nameless_domain
        name = unique_fqdn('nameless')
        id   = write_legacy_custom_domain(name, org_id: source.objid)
        legacy << [id, name]
        Onetime::CustomDomain.dbclient.hdel(Onetime::CustomDomain.dbkey(id), 'display_domain')
        Onetime::CustomDomain.find_by_identifier(id)
      end

      it 'removes a record with no display_domain field, and deletes nothing at the provider', :aggregate_failures do
        domain = nameless_domain

        result = described_class.new(domain: domain).call

        expect([result.removal_committed, domain.exists?]).to eq([true, false])
        expect(vhost).not_to have_received(:delete_vhost)
      end

      it 'deletes nothing at the provider for a record with a blank name' do
        described_class.new(domain: legacy_domain('')).call

        expect(vhost).not_to have_received(:delete_vhost)
      end

      it 'does not report a record with no display_domain field as moved to another organization' do
        domain = nameless_domain

        result = Onetime::Operations::Domains::Transfer.new(
          domain: domain, to_org: target, actor: 'spec', dry_run: false,
        ).call

        expect([result.status, Onetime::CustomDomain.find_by_identifier(domain.identifier).org_id])
          .to eq([:transferred, target.objid])
      end
    end

    # Teardown and Transfer ask whether the record is still stored for its
    # organization before they change anything. A read that fails is not an
    # answer: reporting it as a moved or removed domain tells the caller the
    # domain is gone while it is still there.
    context 'when the stored record cannot be read' do
      let(:source) { Onetime::Organization.new(display_name: 'Unreadable source').tap(&:save) }
      let(:target) { Onetime::Organization.new(display_name: 'Unreadable target').tap(&:save) }
      let(:vhost) { spy('vhost strategy') }
      let(:domain) { create_domain(unique_fqdn('unreadable'), source.objid) }
      let(:unreadable) do
        failing = Class.new(SimpleDelegator) do
          def hmget(*) = raise(Redis::CannotConnectError, 'connection refused')
        end
        Onetime::CustomDomain.find_by_identifier(domain.identifier).tap do |copy|
          allow(copy).to receive(:dbclient).and_return(failing.new(copy.dbclient))
        end
      end

      before { allow(Onetime::DomainValidation::Strategy).to receive(:for_config).and_return(vhost) }

      after do
        domain.destroy! if domain.exists?
        [source, target].each { |org| org.destroy! if org.exists? }
      end

      it 'stops a removal with the read error and leaves the domain in place', :aggregate_failures do
        expect { described_class.new(domain: unreadable).call }.to raise_error(Redis::CannotConnectError)
        expect(vhost).not_to have_received(:delete_vhost)
        expect(domain.exists?).to be(true)
      end

      it 'stops a transfer with the read error and leaves the domain where it is', :aggregate_failures do
        transfer = Onetime::Operations::Domains::Transfer.new(
          domain: unreadable, to_org: target, actor: 'spec', dry_run: false,
        )

        expect { transfer.call }.to raise_error(Redis::CannotConnectError)
        expect(Onetime::CustomDomain.find_by_identifier(domain.identifier).org_id).to eq(source.objid)
      end
    end

    context 'with the sender identity lock' do
      let(:model) { Onetime::CustomDomain::MailerConfig }
      let(:domain) { create_domain(unique_fqdn('lock'), "org-#{SecureRandom.hex(3)}") }
      let(:lock) { model.sender_identity_lock(domain.identifier) }

      before do
        model.create!(
          domain_id: domain.identifier,
          provider: 'ses',
          from_address: 'remove-lock@example.com',
        )
      end

      def stub_teardown
        allow_any_instance_of(Onetime::Operations::DeleteSenderDomain).to receive(:call) do
          yield
          Onetime::Operations::DeleteSenderDomain::Result.new(success: true, message: 'stubbed', error: nil, outcome: :deleted)
        end
      end

      def provision(config, strategy)
        Onetime::Operations::ProvisionSenderDomain.new(mailer_config: config, strategy: strategy).call
      end

      it 'refuses and keeps the domain and its sender config while another holder has the lock' do
        token = lock.acquire(ttl: 60)

        expect do
          described_class.new(domain: domain).call
        end.to raise_error(described_class::Busy)

        expect(domain.exists?).to be true
        expect(model.exists_for_domain?(domain.identifier)).to be true
      ensure
        lock.release(token)
      end

      it 'deletes the local mailer config but never calls remote sender cleanup when preserving' do
        domain_id = domain.identifier
        allow(Onetime::Operations::DeleteSenderDomain).to receive(:new)

        result = described_class.new(domain: domain, keep_vhost: true, keep_sender_identity: true).call

        expect(result.removal_committed).to be true
        expect(domain.exists?).to be false
        expect(model.exists_for_domain?(domain_id)).to be false
        expect(Onetime::Operations::DeleteSenderDomain).not_to have_received(:new)
      end

      it 'holds the lock from the provider teardown through destroy!' do
        seen = {}
        stub_teardown { seen[:teardown] = [lock.locked?, model.exists_for_domain?(domain.identifier)] }
        allow(domain).to receive(:destroy!).and_wrap_original do |original|
          seen[:destroy] = lock.locked?
          original.call
        end

        result = described_class.new(domain: domain).call

        expect(result.removal_committed).to be true
        expect(seen).to eq(teardown: [true, true], destroy: true)
        expect(lock.locked?).to be false
        expect(model.exists_for_domain?(domain.identifier)).to be false
      end

      [:vhost, :sender, :destroy].each do |phase|
        it "renews throughout slow #{phase} work beyond the initial lease" do
          stub_const('Onetime::Operations::SenderIdentityLease::TTL', 1)
          stub_const('Onetime::Operations::SenderIdentityLease::RENEW_INTERVAL', 0.05)
          stale = model.find_by_domain_id(domain.identifier)
          sender_strategy = spy('sender strategy')
          hold = proc do
            token = lock.value
            sleep 1.2
            expect(lock.held_by?(token)).to be true
            expect(lock.acquire(ttl: 1)).to be false
            expect(provision(stale, sender_strategy).error).to include('already in progress')
          end
          stub_teardown { hold.call if phase == :sender }
          if phase == :vhost
            vhost_strategy = double('vhost strategy')
            allow(vhost_strategy).to receive(:delete_vhost) { hold.call; { message: 'done' } }
            allow(Onetime::DomainValidation::Strategy).to receive(:for_config).and_return(vhost_strategy)
          elsif phase == :destroy
            allow(domain).to receive(:destroy!).and_wrap_original { |original| hold.call; original.call }
          end

          result = described_class.new(domain: domain).call

          expect(result.removal_committed).to be true
          expect(domain.exists?).to be false
          expect(lock.locked?).to be false
          expect(sender_strategy).not_to have_received(:provision_dns_records)
        end
      end

      it 'stops before destroy if the watchdog fails during a provider call, even after Redis recovers' do
        stub_const('Onetime::Operations::SenderIdentityLease::RENEW_INTERVAL', 0.01)
        client = lock.dbclient
        allow(lock).to receive(:dbclient).and_return(client)
        allow(model).to receive(:sender_identity_lock).with(domain.identifier).and_return(lock)
        allow(client).to receive(:eval).and_call_original
        attempted = Queue.new
        stub_teardown do
          allow(client).to receive(:eval)
            .with(Onetime::Operations::SenderIdentityLease::RENEW_SCRIPT, [lock.dbkey], anything) do
              attempted << true
              raise IOError, 'renewal unavailable'
            end
          Timeout.timeout(3) { attempted.pop }
          allow(client).to receive(:eval)
            .with(Onetime::Operations::SenderIdentityLease::RENEW_SCRIPT, [lock.dbkey], anything).and_return(1)
        end

        expect do
          described_class.new(domain: domain).call
        end.to raise_error(Onetime::Operations::SenderIdentityLease::Lost, /renewal failed/)

        expect(domain.exists?).to be true
        expect(model.exists_for_domain?(domain.identifier)).to be true
        expect(lock.locked?).to be false
      end

      it 'preserves the successor token when ownership changes during teardown' do
        successor = nil
        stub_teardown do
          lock.force_unlock!
          successor = lock.acquire(ttl: 60)
        end

        expect { described_class.new(domain: domain).call }
          .to raise_error(Onetime::Operations::SenderIdentityLease::Lost, /lock lost/)

        expect(domain.exists?).to be true
        expect(model.exists_for_domain?(domain.identifier)).to be true
        expect(lock.held_by?(successor)).to be true
      ensure
        lock.release(successor) if successor
      end

      it 'returns committed lease loss after real destruction without releasing a successor token' do
        successor = nil
        stub_teardown {}
        allow(domain).to receive(:destroy!).and_wrap_original do |original|
          value = original.call
          lock.force_unlock!
          successor = lock.acquire(ttl: 60)
          value
        end

        result = described_class.new(domain: domain).call

        expect(result.removal_committed).to be true
        expect(result.lease_error).to be_a(Onetime::Operations::SenderIdentityLease::Lost)
        expect(domain.exists?).to be false
        expect(model.exists_for_domain?(domain.identifier)).to be false
        expect(lock.held_by?(successor)).to be true
      ensure
        lock.release(successor) if successor
      end

      it 'does not provision during the removal, nor afterwards from a config loaded before it' do
        stale       = model.find_by_domain_id(domain.identifier)
        strategy    = spy('sender strategy')
        provisioned = nil
        stub_teardown { provisioned = provision(stale, strategy) }

        described_class.new(domain: domain).call
        after_removal = provision(stale, strategy)

        expect(provisioned.error).to include('already in progress')
        expect(after_removal.error).to include('was deleted')
        expect(strategy).not_to have_received(:provision_dns_records)
      end
    end
  end
end

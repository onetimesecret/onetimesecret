# spec/unit/onetime/operations/verify_domain_orphan_spec.rb
#
# frozen_string_literal: true

# Onetime::Operations::VerifyDomain and a record with no organization.
#
# Such a record is never served, so verifying it has nothing to give. It is
# skipped: no ownership check, no status check, nothing written, and the
# result says so. This also covers a copy loaded while the record had no
# organization and used after an operator adopted it: the adoption reset the
# record's verification, and a write from the old copy would undo that reset.
#
# Real datastore: the adoption is a WATCH/MULTI, and the examples compare
# what is stored before and after.

require 'spec_helper'
require 'securerandom'
require 'onetime/operations/verify_domain'
require 'onetime/operations/domains/transfer'
require 'onetime/domain_validation/approximated_strategy'
require 'onetime/models/colonel_audit_event'

RSpec.describe Onetime::Operations::VerifyDomain, 'and a record with no organization', :datastore do
  include LegacyCustomDomainRecords

  let(:model) { Onetime::CustomDomain }
  let(:suffix) { SecureRandom.hex(4) }
  let(:org) { Onetime::Organization.new(display_name: "Verify orphan #{suffix}").tap(&:save) }
  let(:legacy) { [] }
  let(:created) { [] }

  # A strategy that would verify and mark resolving any domain it is asked
  # about, so a write that should not happen shows in the stored record.
  let(:strategy) do
    instance_double(
      Onetime::DomainValidation::BaseStrategy,
      validate_ownership: { validated: true, message: 'TXT record matches', data: { 'txt' => 'match' } },
      check_status: { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } },
      proves_ownership?: true,
      bulk_rate_limit: 0,
    )
  end

  # The unit lane boots without the connection pool claim_orphaned_domain
  # pins its WATCH to; hand it a plain client instead. A block, not and_yield
  # (see claim_orphan_ascii_spec).
  before do
    allow(Onetime).to receive(:with_pinned_dbclient) { |&block| block.call(Familia.dbclient) }
  end

  after do
    created.each do |rec|
      rec.destroy! if rec.exists?
    rescue StandardError => ex
      warn "[verify_domain_orphan_spec cleanup] #{ex.class}: #{ex.message}"
    end
    legacy.each do |id, display|
      reload(id)&.destroy!
    rescue StandardError => ex
      warn "[verify_domain_orphan_spec cleanup] #{ex.class}: #{ex.message}"
    ensure
      remove_legacy_custom_domain(id, display)
    end
    begin
      org.destroy! if org.exists?
    rescue StandardError => ex
      warn "[verify_domain_orphan_spec cleanup] #{ex.class}: #{ex.message}"
    end
  end

  def orphan(display = "orphan-verify-#{suffix}.com")
    id = write_legacy_custom_domain(
      display, org_id: nil,
               fields: { 'txt_validation_host' => '_onetime-challenge-x', 'txt_validation_value' => 'old-value' }
    )
    legacy << [id, display]
    id
  end

  def reload(id)
    model.find_by_identifier(id)
  end

  def stored(id)
    model.dbclient.hgetall(model.dbkey(id))
  end

  it 'skips it: no check, nothing written, reported as skipped' do
    id     = orphan
    before = stored(id)

    result = described_class.new(domain: reload(id), strategy: strategy, persist: true).call

    expect(strategy).not_to have_received(:validate_ownership)
    expect(strategy).not_to have_received(:check_status)
    expect(stored(id)).to eq(before)
    expect([result.skipped, result.persisted, result.dns_validated, result.success?, result.dns_outcome])
      .to eq([true, false, false, true, :skipped])
  end

  it 'counts it as skipped in a bulk run, and verifies the owned domain beside it' do
    id    = orphan
    owned = model.create!("owned-verify-#{suffix}.com", org.objid).tap { |rec| created << rec }

    result = described_class.new(domains: [reload(id), owned], strategy: strategy, persist: true, rate_limit: 0).call

    expect([result.total, result.skipped_count, result.verified_count]).to eq([2, 1, 1])
    expect(result.results.map(&:skipped)).to eq([true, false])
    expect(reload(owned.identifier).ownership_verified).to be(true)
  end

  it 'does not undo the adoption reset from a copy loaded before the adoption' do
    id    = orphan
    stale = reload(id)
    model.claim_orphaned_domain(reload(id), org.objid)
    adopted = stored(id)

    result = described_class.new(domain: stale, strategy: strategy, persist: true).call

    record = reload(id)
    expect([record.org_id, record.ownership_verified, record.resolving]).to eq([org.objid, false, false])
    expect(record.txt_validation_value).not_to eq('old-value')
    expect(stored(id)).to eq(adopted)
    expect(result.respond_to?(:skipped) && result.skipped).to be(true)
  end

  # Only a record stored before names were checked can carry a name with no
  # A-label form. Its check still has to be stored: a failed one is what
  # withdraws ownership_verified.
  it 'stores the result for a legacy record whose name has no A-label form', :aggregate_failures do
    name = "#{'a' * 64}-#{suffix}.example.com"
    id   = write_legacy_custom_domain(
      name, org_id: org.objid,
            fields: { 'txt_validation_host' => '_onetime-challenge-x', 'txt_validation_value' => 'old-value',
                      'ownership_verified' => true, 'resolving' => true }
    )
    legacy << [id, name]
    allow(strategy).to receive(:validate_ownership)
      .and_return({ validated: false, message: 'TXT record not found', data: { 'txt' => 'none' } })

    result = described_class.new(domain: reload(id), strategy: strategy, persist: true).call

    expect([result.error, result.persisted, result.demoted?]).to eq([nil, true, true])
    expect(reload(id).ownership_verified).to be(false)
  end

  # A verification must not bring back a domain removed while its ownership
  # check runs. Saving the copy loaded before the removal would write the
  # record back and take its name again.
  it 'does not write back a domain removed while it was being verified' do
    owned = model.create!("removed-verify-#{suffix}.com", org.objid).tap { |rec| created << rec }
    id    = owned.identifier
    stale = reload(id)

    allow(strategy).to receive(:validate_ownership) do
      reload(id).destroy!
      { validated: true, message: 'TXT record matches', data: { 'txt' => 'match' } }
    end

    result = described_class.new(domain: stale, strategy: strategy, persist: true).call

    expect(model.dbclient.exists(model.dbkey(id))).to eq(0)
    expect(result.persisted).to be(false)
  end

  it 'does not write back a domain moved to another organization while it was being verified' do
    other = Onetime::Organization.new(display_name: "Verify other #{suffix}").tap(&:save)
    owned = model.create!("moved-verify-#{suffix}.com", org.objid).tap { |rec| created << rec }
    id    = owned.identifier
    stale = reload(id)

    allow(strategy).to receive(:validate_ownership) do
      model.dbclient.hset(model.dbkey(id), 'org_id', other.objid.to_json)
      { validated: true, message: 'TXT record matches', data: { 'txt' => 'match' } }
    end

    result = described_class.new(domain: stale, strategy: strategy, persist: true).call

    expect(result.persisted).to be(false)
    expect(reload(id).ownership_verified).not_to be(true)
  ensure
    other&.destroy!
  end

  # The provider has no virtual host for the name (Teardown deleted it with
  # the record), so a check that verifies ownership creates one
  # (check_status, ensure_vhost_exists) and stores its data with a save of
  # the copy. That save runs before persist_changes reads the record again.
  context 'when the provider has no virtual host for the name' do
    let(:strategy) do
      instance_double(
        Onetime::DomainValidation::BaseStrategy,
        validate_ownership: passing_check,
        check_status: { ready: false, message: 'Error: Could not find Virtual Host: example' },
        request_certificate: { status: 'requested', message: 'Virtual host created', data: { 'status' => 'PENDING' } },
        delete_vhost: { deleted: true, message: 'Deleted vhost' },
        proves_ownership?: true,
        bulk_rate_limit: 0,
      )
    end

    def owned(prefix)
      model.create!("#{prefix}-#{suffix}.com", org.objid).tap { |rec| created << rec }
    end

    # Whether the record, its index entries and its listings are stored.
    def stored_state(rec)
      name = rec.display_domain
      [rec.exists?, model.ascii_display_domain_index.get(name), model.display_domain_index.get(name),
       model.instances.member?(rec.identifier), org.domains.members.include?(rec.identifier)]
    end

    def passing_check
      { validated: true, message: 'TXT record matches', data: { 'txt' => 'match' } }
    end

    def removed_during_check(rec)
      allow(strategy).to receive(:validate_ownership) do
        reload(rec.identifier).destroy!
        passing_check
      end
    end

    # The transfer listed the domain under other, which refuses removal
    # while it has domains, so the domain goes first.
    def remove_moved(rec, other)
      reload(rec.identifier)&.destroy! if rec
      other&.destroy!
    end

    # The move an operator makes (colonel endpoint, CLI): org_id, both
    # organization listings and the owners index.
    def moved_during_check(rec, other)
      allow(strategy).to receive(:validate_ownership) do
        Onetime::Operations::Domains::Transfer.new(
          domain: reload(rec.identifier), to_org: other, actor: 'spec', dry_run: false,
        ).call
        passing_check
      end
    end

    it 'creates no virtual host and writes nothing for a domain removed while it was being verified', :aggregate_failures do
      rec   = owned('removed-vhost')
      stale = reload(rec.identifier)
      removed_during_check(rec)

      result = described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(strategy).not_to have_received(:request_certificate)
      expect(stored_state(stale)).to eq([false, nil, nil, false, false])
      expect([result.persisted, result.error]).to eq([false, nil])
    end

    it 'leaves the name free for another organization after a domain removed while it was being verified' do
      rec   = owned('released-vhost')
      stale = reload(rec.identifier)
      removed_during_check(rec)
      described_class.new(domain: stale, strategy: strategy, persist: true).call
      other = Onetime::Organization.new(display_name: "Verify next owner #{suffix}").tap(&:save)

      again = model.create!(rec.display_domain, other.objid)

      expect([again.org_id, again.ownership_verified == true]).to eq([other.objid, false])
    ensure
      again&.destroy!
      other&.destroy!
    end

    it 'creates no virtual host for a domain moved to another organization while it was being verified', :aggregate_failures do
      other = Onetime::Organization.new(display_name: "Verify other #{suffix}").tap(&:save)
      rec   = owned('moved-vhost')
      stale = reload(rec.identifier)
      moved_during_check(rec, other)

      result = described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(strategy).not_to have_received(:request_certificate)
      expect(reload(rec.identifier).then { |now| [now.org_id, now.ownership_verified == true, result.persisted] })
        .to eq([other.objid, false, false])
    ensure
      remove_moved(rec, other)
    end

    # The change arrives while the provider creates the virtual host, after
    # the record was read before that call.
    def change_during_vhost_request
      allow(strategy).to receive(:request_certificate) do
        yield
        { status: 'requested', message: 'Virtual host created', data: { 'status' => 'PENDING' } }
      end
    end

    def vhost_for(name)
      an_object_having_attributes(display_domain: name)
    end

    # Teardown deleted the virtual host before the request returned, so the
    # one the provider just created belongs to no record.
    it 'deletes the virtual host it created and stores nothing for a domain removed while it was being created',
      :aggregate_failures do
      rec   = owned('removed-during-vhost')
      stale = reload(rec.identifier)
      change_during_vhost_request { reload(rec.identifier).destroy! }

      result = described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(strategy).to have_received(:delete_vhost).with(vhost_for(rec.display_domain)).once
      expect([*stored_state(stale), result.persisted]).to eq([false, nil, nil, false, false, false])
    end

    # Removes the record right after the read that follows the provider
    # call (the second still_stored_for_org?), so only the save finds it gone.
    def removed_after_last_read(stale, rec)
      reads = []
      allow(stale).to receive(:still_stored_for_org?).and_wrap_original do |original|
        reads << original.call
        reload(rec.identifier).destroy! if reads.size == 2
        reads.last
      end
    end

    # IdentityGuard refuses the save; the virtual host just created belongs
    # to no record and goes too.
    it 'deletes the virtual host it created when the save finds the domain removed', :aggregate_failures do
      rec   = owned('removed-before-vhost-save')
      stale = reload(rec.identifier)
      removed_after_last_read(stale, rec)

      result = described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(strategy).to have_received(:delete_vhost).with(vhost_for(rec.display_domain)).once
      expect([*stored_state(stale), result.persisted]).to eq([false, nil, nil, false, false, false])
    end

    # The provider keys a virtual host by name, so it now serves the record
    # registered since.
    # Removes the record and registers its name for +other+ while the
    # provider creates the virtual host.
    #
    # @return [Array<Onetime::CustomDomain>] filled with the new record
    def reregister_during_vhost_request(rec, other)
      registered = []
      change_during_vhost_request do
        reload(rec.identifier).destroy!
        registered << model.create!(rec.display_domain, other.objid)
      end
      registered
    end

    it 'keeps the virtual host when another record registered the name while it was being created',
      :aggregate_failures do
      other      = Onetime::Organization.new(display_name: "Verify next owner #{suffix}").tap(&:save)
      rec        = owned('reregistered-during-vhost')
      stale      = reload(rec.identifier)
      registered = reregister_during_vhost_request(rec, other)

      described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(strategy).not_to have_received(:delete_vhost)
      expect(registered.map { |again| reload(again.identifier).org_id }).to eq([other.objid])
    ensure
      registered&.each(&:destroy!)
      other&.destroy!
    end

    it 'serializes cleanup with provisioning for a new registration of the same name', :aggregate_failures do
      other       = Onetime::Organization.new(display_name: "Verify next owner #{suffix}").tap(&:save)
      rec         = owned('reregistered-before-vhost-delete')
      stale       = reload(rec.identifier)
      replacement = nil
      first       = true
      change_during_vhost_request do
        if first
          first = false
          reload(rec.identifier).destroy!
        end
      end
      allow(strategy).to receive(:delete_vhost) do
        replacement = model.create!(rec.display_domain, other.objid)
        described_class.new(domain: reload(replacement.identifier), strategy: strategy, persist: true).call
        { deleted: true, message: 'Deleted vhost' }
      end

      described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(strategy).to have_received(:request_certificate).once
      expect(strategy).to have_received(:delete_vhost).once
      expect(reload(replacement.identifier).org_id).to eq(other.objid)

      described_class.new(domain: reload(replacement.identifier), strategy: strategy, persist: true).call
      expect(strategy).to have_received(:request_certificate).twice
    ensure
      replacement&.destroy!
      other&.destroy!
    end

    it 'does not save a virtual host read while cleanup is about to delete it', :aggregate_failures do
      other       = Onetime::Organization.new(display_name: "Verify next owner #{suffix}").tap(&:save)
      rec         = owned('reregistered-reading-old-vhost')
      stale       = reload(rec.identifier)
      replacement = nil
      nested      = nil
      change_during_vhost_request { reload(rec.identifier).destroy! }
      allow(strategy).to receive(:check_status) do
        if replacement
          { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } }
        else
          { ready: false, message: 'Error: Could not find Virtual Host: example' }
        end
      end
      allow(strategy).to receive(:delete_vhost) do
        replacement = model.create!(rec.display_domain, other.objid)
        nested      = described_class.new(domain: reload(replacement.identifier), strategy: strategy, persist: true).call
        { deleted: true, message: 'Deleted vhost' }
      end

      described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(strategy).to have_received(:delete_vhost).once
      expect(reload(replacement.identifier).vhost).to be_nil
      expect(nested.ssl_ready).to be_nil
    ensure
      replacement&.destroy!
      other&.destroy!
    end

    def drop_name_lock(name)
      model.dbclient.del(model.vhost_lock(name).dbkey)
    end

    context 'when Approximated returns a host after the name lease expires' do
      let(:client) { class_double(Onetime::DomainValidation::ApproximatedClient) }
      let(:strategy) { Onetime::DomainValidation::ApproximatedStrategy.new(client: client) }
      let(:rec) { owned('lost-receipt') }
      let(:data) { { 'id' => 741, 'incoming_address' => rec.display_domain, 'extra' => 'omitted' } }
      let(:response_code) { 201 }
      let(:audit) { Onetime::ColonelAuditEvent }

      before do
        allow(Onetime::DomainValidation::Features).to receive_messages(api_key: 'spec', vhost_target: 'origin.example.com')
        allow(strategy).to receive(:validate_ownership).and_return(passing_check)
        allow(client).to receive(:get_vhost_by_incoming_address)
          .and_raise(HTTParty::ResponseError, 'Could not find Virtual Host: example')
        allow(client).to receive(:create_vhost) do
          reload(rec.identifier).destroy!
          drop_name_lock(rec.display_domain)
          double(code: response_code, parsed_response: { 'data' => data })
        end
        allow(client).to receive(:delete_vhost)
        allow(audit).to receive(:record_security).and_call_original
      end

      def verify_after_removal
        described_class.new(domain: reload(rec.identifier), strategy: strategy, persist: true).call
      end

      it 'retains a targeted audit receipt even after removal without deleting or storing the host', :aggregate_failures do
        result = verify_after_removal

        expect(result.error).to include('Domain vhost lock lost')
        expect(client).to have_received(:create_vhost).once
        expect(client).not_to have_received(:delete_vhost)
        expect(reload(rec.identifier)).to be_nil
        event = audit.recent_security.find { |e| e['target'] == rec.extid }
        expect(event).to include(
          'verb' => 'domain.vhost_lease_lost',
          'detail' => { 'hostname' => rec.display_domain, 'vhost_id' => 741, 'create_status' => 201 }
        )
      end

      it 'retains the lease error even when the audit path fails', :aggregate_failures do
        allow(audit).to receive(:record_security).and_raise(Redis::CannotConnectError)
        expect(verify_after_removal.error).to include('Domain vhost lock lost')
        expect(client).not_to have_received(:delete_vhost)
      end

      it 'records a pre-existing host separately from a newly created one' do
        allow(self).to receive(:response_code).and_return(200)
        verify_after_removal
        expect(audit).to have_received(:record_security).with(hash_including(
          detail: hash_including(create_status: 200, vhost_id: 741)
        ))
      end

      it 'omits the provider ID if the reply names another host' do
        data['incoming_address'] = 'other.example.com'
        verify_after_removal
        expect(audit).to have_received(:record_security).with(hash_including(
          detail: hash_including(vhost_id: nil)
        ))
      end
    end

    # The name lock's key is gone (a failover that dropped it, or it ran
    # out) after the check that no record has the name. Without the lock
    # the delete could reach a new registration's virtual host, so it does
    # not run.
    it 'does not delete the virtual host after losing the name lock before the delete', :aggregate_failures do
      rec   = owned('lock-lost-before-vhost-delete')
      stale = reload(rec.identifier)
      armed = false
      change_during_vhost_request do
        reload(rec.identifier).destroy!
        armed = true
      end
      allow(model).to receive(:record_for_display_domain).and_wrap_original do |original, *args|
        original.call(*args).tap { drop_name_lock(rec.display_domain) if armed }
      end

      result = described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(strategy).to have_received(:request_certificate).once
      expect(strategy).not_to have_received(:delete_vhost)
      expect([*stored_state(stale), result.persisted]).to eq([false, nil, nil, false, false, false])
    end

    # The lock is lost while the provider creates the virtual host. The
    # operation stops: nothing is deleted or stored, and the log names the
    # lost lock rather than a failed creation.
    it 'stops without deleting or storing anything after losing the name lock during the creation',
      :aggregate_failures do
      rec   = owned('lock-lost-during-vhost')
      stale = reload(rec.identifier)
      change_during_vhost_request do
        reload(rec.identifier).destroy!
        drop_name_lock(rec.display_domain)
      end
      operation = described_class.new(domain: stale, strategy: strategy, persist: true)
      log       = instance_spy(SemanticLogger::Logger)
      allow(operation).to receive(:logger).and_return(log)

      result = operation.call

      expect(strategy).not_to have_received(:delete_vhost)
      expect([*stored_state(stale), result.persisted]).to eq([false, nil, nil, false, false, false])
      expect(log).to have_received(:error).with('Domain vhost verification lock lost', hash_including(:error))
      expect(log).not_to have_received(:error).with('Error creating vhost', anything)
    end

    # The lock is lost once the result is saved: the lease checks it a last
    # time after the save. The record already carries the result, so the
    # run reports what it stored instead of a failed check.
    it 'reports the result it saved after losing the name lock once the save is done', :aggregate_failures do
      rec   = owned('lock-lost-after-save')
      stale = reload(rec.identifier)
      allow(strategy).to receive(:check_status)
        .and_return({ ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } })
      allow(stale).to receive(:save).and_wrap_original do |original, *args, **options|
        original.call(*args, **options).tap { drop_name_lock(rec.display_domain) }
      end
      operation = described_class.new(domain: stale, strategy: strategy, persist: true)
      log       = instance_spy(SemanticLogger::Logger)
      allow(operation).to receive(:logger).and_return(log)

      result = operation.call
      now    = reload(rec.identifier)

      expect([now.ownership_verified, now.resolving]).to eq([true, true])
      expect([result.persisted, result.error, result.changed?, result.current_state, result.ssl_ready])
        .to eq([true, nil, true, :verified, true])
      expect(log).to have_received(:warn)
        .with('Domain vhost verification lock lost after the result was saved', hash_including(:error))
      expect(log).not_to have_received(:error)
    end

    # A save that failed stored nothing, so a lock lost by then is still
    # reported as the failed run it is.
    it 'still fails after losing the name lock when the save did not go through', :aggregate_failures do
      rec   = owned('lock-lost-failed-save')
      stale = reload(rec.identifier)
      allow(strategy).to receive(:check_status)
        .and_return({ ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } })
      allow(stale).to receive(:save) do
        drop_name_lock(rec.display_domain)
        raise Redis::CannotConnectError, 'datastore unavailable'
      end

      result = described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(result.persisted).to be(false)
      expect(result.error).to match(/Domain vhost lock lost/)
      expect(reload(rec.identifier).resolving).not_to be(true)
    end

    it 'keeps the move, and the virtual host, of a domain moved to another organization while it was being created',
      :aggregate_failures do
      other = Onetime::Organization.new(display_name: "Verify other #{suffix}").tap(&:save)
      rec   = owned('moved-during-vhost')
      stale = reload(rec.identifier)
      change_during_vhost_request { model.dbclient.hset(model.dbkey(rec.identifier), 'org_id', other.objid.to_json) }

      result = described_class.new(domain: stale, strategy: strategy, persist: true).call

      expect(strategy).not_to have_received(:delete_vhost)
      expect(reload(rec.identifier).then { |now| [now.org_id, now.ownership_verified == true, result.persisted] })
        .to eq([other.objid, false, false])
    ensure
      other&.destroy!
    end

    # No strategy is passed in: VerifyDomain picks one per domain, its
    # override or the install's. The domain is overridden to Approximated on
    # an install whose own strategy is another one (+caddy+ here). An
    # operator clears the override while Approximated creates the virtual
    # host; the copy reads the cleared override again before its save, and
    # the record is removed right after that read, so the save finds it
    # gone. The virtual host is Approximated's, so Approximated deletes it.
    context 'when the override is cleared while the virtual host is created' do
      let(:caddy) do
        instance_double(
          Onetime::DomainValidation::BaseStrategy,
          validate_ownership: passing_check,
          check_status: { ready: false, message: 'Error: Could not find Virtual Host: example' },
          request_certificate: { status: 'requested', message: 'Virtual host created', data: { 'status' => 'PENDING' } },
          delete_vhost: { deleted: false, message: 'No virtual host to delete' },
          proves_ownership?: true,
          bulk_rate_limit: 0,
        )
      end

      before do
        approximated = strategy
        allow(Onetime::DomainValidation::Features).to receive(:install_allows_override?).and_return(true)
        allow(Onetime::DomainValidation::Strategy).to receive(:for_config) do |domain|
          Onetime::DomainValidation::Features.override_strategy_name(domain) == 'approximated' ? approximated : caddy
        end
      end

      def overridden(prefix)
        owned(prefix).tap do |rec|
          model.dbclient.hset(rec.dbkey, 'validation_strategy', Familia::JsonSerializer.dump('approximated'))
        end
      end

      # The second reload_validation_strategy! is the one before the save in
      # ensure_vhost_exists (the first starts verify_single).
      def removed_after_strategy_reread(stale, rec)
        reads = 0
        allow(stale).to receive(:reload_validation_strategy!).and_wrap_original do |original|
          original.call.tap { reload(rec.identifier).destroy! if (reads += 1) == 2 }
        end
      end

      it 'deletes the virtual host with the strategy that created it', :aggregate_failures do
        rec   = overridden('override-cleared-during-vhost')
        stale = reload(rec.identifier)
        change_during_vhost_request { model.dbclient.hdel(rec.dbkey, 'validation_strategy') }
        removed_after_strategy_reread(stale, rec)

        described_class.new(domain: stale, persist: true).call

        expect(strategy).to have_received(:request_certificate).once
        expect(strategy).to have_received(:delete_vhost).with(vhost_for(rec.display_domain)).once
        expect(caddy).not_to have_received(:delete_vhost)
      end
    end
  end
end

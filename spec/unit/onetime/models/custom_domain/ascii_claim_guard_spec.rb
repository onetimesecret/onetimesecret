# spec/unit/onetime/models/custom_domain/ascii_claim_guard_spec.rb
#
# frozen_string_literal: true

# CustomDomain::IdentityGuard: every write path either keeps the ASCII
# display-domain claim in step with the stored record or is refused.
#
# ascii_display_domain_index holds one entry per DNS name (its A-label
# form). create! takes the entry before it saves; the guard covers the other
# writers:
#
# - a record that is not stored yet claims its name on a full write, and is
#   refused when another record holds the name or the name has no A-label
#   form;
# - a stored record cannot change its identity fields (display_domain and
#   the parts derived from it) through any writer;
# - a stored record whose identity is unchanged saves without touching the
#   index, including one registered before the index existed.
#
# Real datastore: the claim is a server-side compare-and-set and the guard
# reads the stored hash, so doubles would prove nothing.

require 'spec_helper'
require 'delegate'
require 'securerandom'
require 'onetime/operations/domains/teardown'
require 'onetime/operations/domains/transfer'
require 'onetime/operations/verify_domain'

# rubocop:disable RSpec/SpecFilePathFormat
RSpec.describe Onetime::CustomDomain, 'ASCII claim guard', :datastore do
  let(:suffix) { SecureRandom.hex(4) }
  let(:unicode_name) { "bücher-#{suffix}.com" }
  let(:ascii_name) { described_class.ascii_display_domain(unicode_name) }
  let(:index) { described_class.ascii_display_domain_index }
  let(:records) { [] }
  let(:org) { Onetime::Organization.new(display_name: "Guard #{suffix}").tap(&:save) }

  after do
    records.each do |rec|
      rec.destroy! if rec.exists?
    rescue StandardError => ex
      warn "[ascii_claim_guard_spec cleanup] #{ex.class}: #{ex.message}"
    end
    index.remove_field(ascii_name)
    org.destroy! if org.exists?
  end

  def build(name = unicode_name, org_id: org.objid)
    described_class.new(display_domain: name, org_id: org_id).tap { |rec| records << rec }
  end

  def create(name = unicode_name)
    described_class.create!(name, org.objid).tap { |rec| records << rec }
  end

  def reload(rec)
    described_class.find_by_identifier(rec.identifier)
  end

  # Stand-in for a domain registered before ascii_display_domain_index existed.
  def without_ascii_entry(rec)
    index.remove_field(described_class.ascii_display_domain(rec.display_domain))
    rec
  end

  describe 'a record saved without create!' do
    it 'claims its ASCII name on save' do
      rec = build

      expect([rec.save, index.get(ascii_name)]).to eq([true, rec.identifier])
    end

    it 'claims its ASCII name on save_if_not_exists!' do
      rec = build

      expect([rec.save_if_not_exists!, index.get(ascii_name)]).to eq([true, rec.identifier])
    end

    it 'claims its ASCII name on commit_fields' do
      rec = build
      rec.commit_fields

      expect([rec.exists?, index.get(ascii_name)]).to eq([true, rec.identifier])
    end

    it 'is refused when another record holds the name in its other spelling, and writes nothing' do
      holder = create(unicode_name)
      rec    = build(ascii_name)

      expect { rec.save }.to raise_error(Onetime::Problem, 'Domain already registered')
      expect([rec.exists?, index.get(ascii_name), described_class.display_domain_index.get(ascii_name)])
        .to eq([false, holder.identifier, nil])
    end

    it 'is refused when the name has no A-label form, and writes nothing' do
      rec = build("#{'ü' * 70}.com")

      expect { rec.save }.to raise_error(Onetime::Problem, /DNS name limits/)
      expect(rec.exists?).to be(false)
    end

    it 'releases the claim it took when the save does not land' do
      released = []
      real     = index
      recorder = Class.new(SimpleDelegator) do
        define_method(:release_field) do |field, val|
          released << [field, val]
          super(field, val)
        end
      end
      allow(described_class).to receive(:ascii_display_domain_index).and_return(recorder.new(real))
      rec = build(org_id: nil)

      expect { rec.save }.to raise_error(Onetime::Problem, 'Organization ID required')
      expect([rec.exists?, real.get(ascii_name), released]).to eq([false, nil, [[ascii_name, rec.identifier]]])
    end

    it 'keeps the claim when the record was stored but a later step of the save raised' do
      failing = Class.new(SimpleDelegator) do
        define_method(:[]=) { |*| raise Redis::CannotConnectError, 'lookup write failed' }
      end
      allow(described_class).to receive(:objid_lookup).and_return(failing.new(described_class.objid_lookup))
      rec     = build

      expect { rec.save }.to raise_error(Redis::CannotConnectError)
      expect([rec.exists?, index.get(ascii_name)]).to eq([true, rec.identifier])
    end

    it 'leaves the claim create! took in place' do
      rec = create

      expect(index.get(ascii_name)).to eq(rec.identifier)
    end

    # The same canonical-host check create! applies: no record may be
    # registered under a host the deployment serves, or a subdomain of its
    # anchor host's base domain. The canonical host set is stubbed at its
    # single derivation point, so the example does not depend on the lane's
    # site.host.
    context 'when the name overlaps the canonical site host' do
      let(:site_host) { "app.guard-#{suffix}.net" }
      let(:overlap_message) { 'This domain overlaps with the default site domain' }

      before do
        allow(Onetime::Utils::CanonicalHosts).to receive_messages(
          normalized_hosts: [site_host], normalized_anchor_hosts: [site_host],
        )
      end

      after { [site_host, "secrets.guard-#{suffix}.net"].each { |name| index.remove_field(name) } }

      {
        'save' => ->(rec) { rec.save },
        'commit_fields' => ->(rec) { rec.commit_fields },
        'save_if_not_exists!' => ->(rec) { rec.save_if_not_exists! },
      }.each do |writer, write|
        {
          'the site host itself' => ->(suffix) { "app.guard-#{suffix}.net" },
          'a subdomain under the site host\'s base domain' => ->(suffix) { "secrets.guard-#{suffix}.net" },
        }.each do |label, name_for|
          it "refuses #{label} on #{writer}, and writes and claims nothing" do
            name = name_for.call(suffix)
            rec  = build(name)

            expect { write.call(rec) }.to raise_error(Onetime::Problem, overlap_message)
            expect([rec.exists?, index.get(name), described_class.display_domain_index.get(name)])
              .to eq([false, nil, nil])
          end
        end

        # A spelling the IDNA mapping turns into one of those names is
        # claimed under that name. Stored, the first two would be found by
        # a lookup of the site host and answer for it. The rewritten
        # character is in the base domain: as typed, that is another base
        # domain than the site host's.
        {
          'the site host spelled with a soft hyphen' =>
            ->(suffix) { ["app.gu\u00ADard-#{suffix}.net", "app.guard-#{suffix}.net"] },
          'the site host spelled with a fullwidth letter' =>
            ->(suffix) { ["app.\uFF47uard-#{suffix}.net", "app.guard-#{suffix}.net"] },
          'a subdomain under the site host\'s base domain spelled with a soft hyphen' =>
            ->(suffix) { ["secrets.gu\u00ADard-#{suffix}.net", "secrets.guard-#{suffix}.net"] },
        }.each do |label, names_for|
          it "refuses #{label} on #{writer}, and writes nothing and takes no claim" do
            name, wire_name = names_for.call(suffix)
            rec             = build(name)

            expect { write.call(rec) }.to raise_error(Onetime::Problem, overlap_message)
            expect([rec.exists?, index.get(wire_name), described_class.display_domain_index.get(name)])
              .to eq([false, nil, nil])
            expect(described_class.resolve_domain_id(wire_name)).to be_nil
          end
        end
      end
    end

    # For a few names the wire form of the stored name and the wire form
    # of its display form differ: the order of lower-casing and NFC decides
    # them. The entry is made for the stored name, so the check is given
    # that string.
    it 'refuses a name that is the site host on the wire as stored, though not in its display form' do
      name      = "x\u1FBC\u0342y-#{suffix}.com"
      site_host = described_class.ascii_display_domain(name)
      allow(Onetime::Utils::CanonicalHosts).to receive_messages(
        normalized_hosts: [site_host], normalized_anchor_hosts: [site_host],
      )
      rec       = build(name)

      expect(described_class.ascii_display_domain(described_class.display_domain(name))).not_to eq(site_host)
      expect { rec.save }.to raise_error(Onetime::Problem, 'This domain overlaps with the default site domain')
      expect([rec.exists?, index.get(site_host)]).to eq([false, nil])
    ensure
      index.remove_field(site_host) if site_host
    end

    it 'does not apply the canonical-host check to a record that is already stored' do
      rec        = create
      allow(Onetime::Utils::CanonicalHosts).to receive_messages(
        normalized_hosts: [unicode_name], normalized_anchor_hosts: [unicode_name],
      )
      rec.status = 'reviewed'

      expect([rec.save, reload(rec).status]).to eq([true, 'reviewed'])
    end
  end

  describe 'a stored record' do
    it 'saves a change to other fields' do
      rec        = create
      rec.status = 'reviewed'

      expect([rec.save, reload(rec).status]).to eq([true, 'reviewed'])
    end

    it 'refuses a changed display_domain on save and leaves the stored record as it was' do
      rec                = create
      rec.display_domain = "other-#{suffix}.com"

      expect { rec.save }.to raise_error(Onetime::Problem, 'The domain name of a custom domain cannot be changed')
      expect(reload(rec).display_domain).to eq(unicode_name)
    end

    it 'refuses a change to a derived field alone' do
      rec     = create
      rec.trd = 'www'

      expect { rec.save }.to raise_error(Onetime::Problem, 'The domain name of a custom domain cannot be changed')
      expect(reload(rec).trd).to eq('')
    end

    it 'refuses a changed identity field on commit_fields' do
      rec             = create
      rec.base_domain = "other-#{suffix}.com"

      expect { rec.commit_fields }.to raise_error(Onetime::Problem, 'The domain name of a custom domain cannot be changed')
      expect(reload(rec).base_domain).to eq(unicode_name)
    end

    it 'refuses to blank the name of a stored record' do
      rec = create
      described_class.new(objid: rec.identifier, org_id: org.objid).tap do |blank|
        expect { blank.commit_fields }.to raise_error(Onetime::Problem, 'The domain name of a custom domain cannot be changed')
      end
      expect(reload(rec).display_domain).to eq(unicode_name)
    end

    # A copy loaded before the record was removed (the refresh job loads a
    # page, then checks one domain at a time; the verify endpoint loads the
    # record before its DNS calls) is not stored again once the removal has
    # finished: not as a new record, and without the index entries the
    # removal released. The WATCH alone does not cover this: the guard's
    # first read already finds no key.
    context 'when the record was removed after this copy was loaded' do
      def stored_state(copy)
        [copy.exists?, index.get(ascii_name), described_class.display_domain_index.get(unicode_name),
         described_class.instances.member?(copy.identifier), org.domains.members.include?(copy.identifier)]
      end

      it 'refuses save of a copy loaded before Domains::Teardown removed the record, and stores nothing', :aggregate_failures do
        rec         = create
        copy        = reload(rec)
        copy.status = 'stale'
        # The removal the domains API and the CLI run (RemoveDomain,
        # Domains::Remove): provider vhost, sender identity, then destroy!.
        Onetime::Operations::Domains::Teardown.new(domain: reload(rec)).call

        expect { copy.save }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect(stored_state(copy)).to eq([false, nil, nil, false, false])
      end

      def removed_copy
        rec  = create
        copy = reload(rec)
        rec.destroy!
        copy
      end

      {
        'save' => ->(rec) { rec.save },
        'commit_fields' => ->(rec) { rec.commit_fields },
        'save_if_not_exists!' => ->(rec) { rec.save_if_not_exists! },
      }.each do |writer, write|
        it "refuses #{writer} of a copy from a finder, and stores nothing and takes no entry", :aggregate_failures do
          copy        = removed_copy
          copy.status = 'stale'

          expect { write.call(copy) }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
          expect(stored_state(copy)).to eq([false, nil, nil, false, false])
        end
      end

      it 'refuses save of a copy from load_multi (the refresh job loader)', :aggregate_failures do
        rec  = create
        copy = described_class.load_multi([rec.identifier]).first
        rec.destroy!

        expect { copy.save }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect(stored_state(copy)).to eq([false, nil, nil, false, false])
      end

      it 'refuses save of the object create! returned', :aggregate_failures do
        rec = create
        reload(rec).destroy!

        expect { rec.save }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect(stored_state(rec)).to eq([false, nil, nil, false, false])
      end

      it 'refuses save of a record this object stored itself without create!', :aggregate_failures do
        rec = build
        rec.save
        reload(rec).destroy!

        expect { rec.save }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect([rec.exists?, index.get(ascii_name)]).to eq([false, nil])
      end

      it 'refuses save of a refreshed copy', :aggregate_failures do
        rec  = create
        copy = described_class.new(objid: rec.identifier).refresh
        rec.destroy!

        expect { copy.save }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect(stored_state(copy)).to eq([false, nil, nil, false, false])
      end

      it 'still saves a copy whose record is stored' do
        rec         = create
        copy        = reload(rec)
        copy.status = 'reviewed'

        expect([copy.save, reload(rec).status]).to eq([true, 'reviewed'])
      end

      # A partial write stores a hash of just the written fields and lists
      # the record in instances again (FetchDomainFavicon, SetValidationStrategy
      # and VerifyDomain write this way).
      {
        'save_fields' => ->(rec) { rec.tap { |copy| copy.status = 'stale' }.save_fields(:status) },
        'multi_field_update' => ->(rec) { rec.multi_field_update(status: 'stale') },
        'multi_field_fast_write' => ->(rec) { rec.multi_field_fast_write(status: 'stale') },
        'a fast writer' => ->(rec) { rec.status!('stale') },
      }.each do |writer, write|
        it "refuses #{writer} on a copy of a removed record, and stores nothing", :aggregate_failures do
          copy = removed_copy

          expect { write.call(copy) }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
          expect(stored_state(copy)).to eq([false, nil, nil, false, false])
        end
      end

      # An adoption (CustomDomain.claim_orphaned_domain) writes with
      # atomic_write.
      it 'refuses atomic_write on a copy of a removed record, and stores nothing', :aggregate_failures do
        copy = removed_copy

        expect { copy.atomic_write { copy.status = 'stale' } }
          .to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect(stored_state(copy)).to eq([false, nil, nil, false, false])
      end

      # A Redis::Future is a BasicObject: it has no nil?, so the check for
      # it comes first.
      it 'treats a fast writer given a Redis::Future as a read' do
        future = Redis::Future.new([:hget, 'key', 'status'], nil, false)

        expect(removed_copy.send(:fast_writer_read?, [future])).to be(true)
      end

      # load_multi_by_keys reaches instantiate_from_hash, a Familia method
      # marked @api private. If a Familia release stops building instances
      # there, this example fails instead of the guard failing open.
      it 'refuses save of a copy from load_multi_by_keys', :aggregate_failures do
        rec  = create
        copy = described_class.load_multi_by_keys([rec.dbkey]).first
        rec.destroy!

        expect { copy.save }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect(stored_state(copy)).to eq([false, nil, nil, false, false])
      end

      # Familia's refresh! does not raise for a missing key (its EXISTS check
      # reads an Integer, which is always truthy) and reads no fields. A new
      # object refreshed that way is still a new record.
      it 'leaves a new object unmarked when refresh! finds no key' do
        fresh = build
        fresh.refresh!

        expect([fresh.save, fresh.exists?]).to eq([true, true])
      end

      def transfer(copy, to_org)
        Onetime::Operations::Domains::Transfer.new(domain: copy, to_org: to_org, actor: 'spec', dry_run: false).call
      end

      # Domains::Transfer refuses this itself, under the name lock and before
      # any write: its check of the stored record finds none. The guard's
      # own refusal of a removed copy is pinned by the save examples above.
      it 'refuses Domains::Transfer of a copy of a removed record, and moves nothing', :aggregate_failures do
        other = Onetime::Organization.new(display_name: "Guard transfer #{suffix}").tap(&:save)
        copy  = removed_copy

        expect { transfer(copy, other) }.to raise_error(Onetime::Problem, /Custom domain not found/)
        expect([*stored_state(copy), other.domains.members]).to eq([false, nil, nil, false, false, []])
      ensure
        other&.destroy!
      end

      # The fields of CustomDomain are all defined before IdentityGuard is
      # prepended. A field added after it would get an unguarded fast writer.
      it 'wraps the fast writer of every field' do
        names = described_class.field_types.values.filter_map(&:fast_method_name)

        expect(names.map { |name| described_class.instance_method(name).owner }.uniq)
          .to eq([described_class::IdentityGuard])
      end

      it 'still writes fields of a copy whose record is stored' do
        rec  = create
        copy = reload(rec)
        copy.multi_field_update(status: 'reviewed')

        expect(reload(rec).status).to eq('reviewed')
      end
    end

    # Give the competing request its own connection even if a previous
    # example replaced the process-wide pool or connection provider.
    shared_context 'with a domain connection pool' do
      include OnetimeStateHelpers

      around do |example|
        snapshot = snapshot_familia_pool_config
        pool     = ConnectionPool.new(size: 2, timeout: 5) { Familia.create_dbclient }
        Onetime::Runtime.update_infrastructure(database_pool: pool)
        Familia.connection_provider = Onetime.pooled_connection_provider(pool)
        example.run
      ensure
        restore_familia_pool_config(snapshot)
        pool&.shutdown(&:close)
      end
    end

    # A copy loaded before an operator moved the record to another
    # organization (Domains::Transfer, run by the colonel endpoint and the
    # CLI) writes nothing: a full write would put the old organization back,
    # and a partial write would change the record on behalf of an
    # organization that no longer owns it. Domains::Transfer itself still
    # moves the record, from the copy it loaded.
    context 'when the record moved to another organization after this copy was loaded' do
      include_context 'with a domain connection pool'
      include ConcurrentConfigWriterHelpers

      let(:other_org) { Onetime::Organization.new(display_name: "Guard moved #{suffix}").tap(&:save) }
      let(:moved) { [other_org.objid, other_org.objid, true, false, nil] }

      # The transfer listed the record under other_org, which refuses
      # removal while it lists a domain, so the records go first.
      after do
        records.each { |rec| reload(rec)&.destroy! }
        other_org.destroy! if other_org.exists?
      rescue StandardError => ex
        warn "[ascii_claim_guard_spec cleanup] #{ex.class}: #{ex.message}"
      end

      def transfer(copy)
        Onetime::Operations::Domains::Transfer.new(domain: copy, to_org: other_org, actor: 'spec', dry_run: false).call
      end

      def moved_copy
        rec  = create
        copy = reload(rec)
        transfer(reload(rec))
        copy
      end

      # Stored org_id, owners entry, both listings, and the field the
      # examples write.
      def stored_owner(copy)
        id     = copy.identifier
        stored = reload(copy)
        [stored.org_id, described_class.owners.get(id), other_org.domains.members.include?(id),
         org.domains.members.include?(id), stored.status]
      end

      {
        'save' => ->(rec) { rec.save },
        'commit_fields' => ->(rec) { rec.commit_fields },
      }.each do |writer, write|
        it "refuses #{writer} of the copy, and leaves the record with the organization it moved to", :aggregate_failures do
          copy        = moved_copy
          copy.status = 'stale'

          expect { write.call(copy) }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
          expect(stored_owner(copy)).to eq(moved)
        end
      end

      {
        'save_fields' => ->(rec) { rec.tap { |copy| copy.status = 'stale' }.save_fields(:status) },
        'multi_field_update' => ->(rec) { rec.multi_field_update(status: 'stale') },
        'multi_field_fast_write' => ->(rec) { rec.multi_field_fast_write(status: 'stale') },
        'a fast writer' => ->(rec) { rec.status!('stale') },
      }.each do |writer, write|
        it "refuses #{writer} on the copy, and writes nothing", :aggregate_failures do
          copy = moved_copy

          expect { write.call(copy) }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
          expect(stored_owner(copy)).to eq(moved)
        end
      end

      it 'refuses atomic_write on the copy, and writes nothing', :aggregate_failures do
        copy = moved_copy

        expect { copy.atomic_write { copy.status = 'stale' } }
          .to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect(stored_owner(copy)).to eq(moved)
      end

      it 'refuses move_to_organization on the copy, and writes nothing', :aggregate_failures do
        copy = moved_copy

        expect { copy.move_to_organization(org.objid) { copy.add_to_organization_domains(org, 1.0) } }
          .to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect(stored_owner(copy)).to eq(moved)
      end

      it 'lets Domains::Transfer move the copy it loaded, and that copy save again afterwards', :aggregate_failures do
        rec  = create
        copy = reload(rec)

        expect(transfer(copy).status).to eq(:transferred)
        copy.status = 'after the move'
        expect(copy.save).to be(true)
        expect(stored_owner(copy)).to eq([other_org.objid, other_org.objid, true, false, 'after the move'])
      end

      # Domains::Transfer writes org_id and the timestamp, not the rest of
      # the copy it loaded. A check result stored after that copy was read
      # stays stored, whichever of the two has the name lock.
      def passing_check_of(rec)
        strategy = instance_double(
          Onetime::DomainValidation::BaseStrategy,
          validate_ownership: { validated: true, data: { 'txt' => 'match' } },
          check_status: { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } },
          proves_ownership?: true,
        )
        operation = Onetime::Operations::VerifyDomain.new(domain: reload(rec), strategy: strategy)
        allow(operation).to receive(:enqueue_favicon_fetch)
        operation.call
      end

      # Stored org_id and the ownership fields a passing check writes.
      def stored_check(rec)
        stored = reload(rec)
        [stored.org_id, stored.ownership_verified, stored.verified_confirmed_at.to_i.positive?]
      end

      it 'keeps a check result stored after the transfer loaded the domain', :aggregate_failures do
        rec   = create
        copy  = reload(rec)
        check = passing_check_of(rec)

        expect([check.persisted, check.vhost_check_skipped, transfer(copy).status]).to eq([true, false, :transferred])
        expect(stored_check(rec)).to eq([other_org.objid, true, true])
        expect(reload(rec).resolving).to be(true)
      end

      # The check finds the name lock taken and stores its TXT result alone
      # (VerifyDomain#persist_changes), before the transfer writes.
      it 'keeps a TXT result stored while the transfer has the name lock', :aggregate_failures do
        rec   = create
        copy  = reload(rec)
        check = nil
        allow(copy).to receive(:stored_state_for_org).and_wrap_original do |read|
          check = passing_check_of(rec)
          read.call
        end

        expect(transfer(copy).status).to eq(:transferred)
        expect([check.persisted, check.vhost_check_skipped]).to eq([true, true])
        expect(stored_check(rec)).to eq([other_org.objid, true, true])
      end

      it 'stores no other field of the copy it moves', :aggregate_failures do
        rec         = create
        copy        = reload(rec)
        copy.status = 'not saved'

        expect(transfer(copy).status).to eq(:transferred)
        expect(reload(rec).then { |stored| [stored.org_id, stored.status] }).to eq([other_org.objid, nil])
        expect(reload(rec).updated.to_i).to be >= rec.updated.to_i
      end

      it 'preserves both organization listings when the destination add fails', :aggregate_failures do
        rec  = create
        copy = reload(rec)
        allow(copy).to receive(:add_to_organization_domains).and_raise(Redis::CannotConnectError, 'listing write failed')

        expect { transfer(copy) }.to raise_error(RuntimeError, /Failed to add domain to organization collection/)
        expect(stored_owner(rec)).to eq([org.objid, org.objid, false, true, nil])
      end

      it 'leaves ownership intact when the destination listing has the wrong type', :aggregate_failures do
        rec = create
        key = other_org.domains.dbkey
        described_class.dbclient.set(key, 'invalid listing')

        expect { transfer(reload(rec)) }.to raise_error(Onetime::Problem, /Invalid organization domain listing/)
        expect(reload(rec).org_id).to eq(org.objid)
        expect(described_class.owners.get(rec.identifier)).to eq(org.objid)
        expect(org.domains.members).to include(rec.identifier)
      ensure
        described_class.dbclient.del(key) if key
      end

      def fail_add_during(copy, &)
        allow(copy).to receive(:add_to_organization_domains).with(other_org, anything) do
          as_concurrent_writer(&)
          raise Redis::CannotConnectError, 'listing write failed'
        end
      end

      # The destination write is the barrier. The transfer cannot continue
      # until a second thread using its own connection has tried teardown.
      def competing_teardown(stale, timeout: 5)
        worker = Thread.new do
          Onetime::Operations::Domains::Teardown.new(domain: stale).call
        rescue Onetime::Operations::Domains::Teardown::Busy
          :busy
        end
        raise 'teardown did not finish in time' unless worker.join(timeout)

        worker.value
      ensure
        worker.kill.join(1) if worker&.alive?
      end

      it 'stops a stalled teardown worker on timeout' do
        teardown = instance_double(Onetime::Operations::Domains::Teardown)
        allow(Onetime::Operations::Domains::Teardown).to receive(:new).and_return(teardown)
        stalled = nil
        allow(teardown).to receive(:call) do
          stalled = Thread.current
          sleep 3
        end
        expect { competing_teardown(create, timeout: 0.2) }.to raise_error('teardown did not finish in time')
        expect(stalled).not_to be_alive
      end

      def domain_assets(rec)
        [rec.brand.hgetall, rec.logo.hgetall, rec.icon.hgetall, rec.favicon_fetch_status, rec.vhost]
      end

      25.times do |iteration|
        it "refuses teardown during a failed transfer and preserves all domain assets (#{iteration + 1})", :aggregate_failures do
          rec      = create
          provider = instance_double(Onetime::DomainValidation::BaseStrategy, delete_vhost: { deleted: true })
          allow(Onetime::DomainValidation::Strategy).to receive(:for).and_return(provider)
          rec.brand.update('primary_color' => '#336699')
          rec.logo.update('encoded' => 'logo')
          rec.icon.update('encoded' => 'favicon')
          rec.multi_field_update(favicon_fetch_status: 'COMPLETED', vhost: { 'id' => 741 }.to_json)
          assets  = domain_assets(reload(rec))
          stale   = reload(rec)
          copy    = reload(rec)
          outcome = nil
          fail_add_during(copy) { outcome = competing_teardown(stale) }

          expect { transfer(copy) }.to raise_error(RuntimeError, /Failed to add domain .*listing write failed/)
          expect(copy).to have_received(:add_to_organization_domains).once
          expect(outcome).to eq(:busy)
          expect(stored_owner(rec)).to eq([org.objid, org.objid, false, true, nil])
          expect(domain_assets(reload(rec))).to eq(assets)
          expect(provider).not_to have_received(:delete_vhost)
        end
      end

      it 'does not undo a successful retry after losing the lease during a failed add', :aggregate_failures do
        rec  = create
        copy = reload(rec)
        lock = described_class.vhost_lock(rec.display_domain)
        fail_add_during(copy) do
          lock.dbclient.del(lock.dbkey)
          expect(reload(rec).org_id).to eq(org.objid)
          expect(transfer(reload(rec)).status).to eq(:transferred)
        end

        expect { transfer(copy) }.to raise_error(RuntimeError, /Failed to add domain/)
        expect(stored_owner(rec)).to eq(moved)
      end

      def after_queuing_destination(copy)
        allow(copy).to receive(:add_to_organization_domains).and_wrap_original do |original, *args|
          original.call(*args)
          yield
        end
      end

      it 'discards a queued transfer if only the name lease changes', :aggregate_failures do
        rec  = create
        copy = reload(rec)
        lock = described_class.vhost_lock(rec.display_domain)
        after_queuing_destination(copy) { as_concurrent_writer { lock.dbclient.set(lock.dbkey, 'successor', ex: 60) } }

        expect { transfer(copy) }.to raise_error(Onetime::Operations::Domains::Transfer::Busy)
        expect(lock.dbclient.get(lock.dbkey)).to eq('successor')
        expect(stored_owner(rec)).to eq([org.objid, org.objid, false, true, nil])
      ensure
        lock.release('successor')
      end

      it 'discards the whole transfer if the add fails after queuing the destination listing', :aggregate_failures do
        rec  = create
        copy = reload(rec)
        after_queuing_destination(copy) { raise Redis::CannotConnectError, 'failed after queuing the listing' }

        expect { transfer(copy) }.to raise_error(RuntimeError, /Failed to add domain to organization collection/)
        expect(stored_owner(rec)).to eq([org.objid, org.objid, false, true, nil])
      end

      it 'saves a copy refreshed after the move, and keeps the move' do
        copy        = moved_copy
        copy.refresh!
        copy.status = 'refreshed'

        expect([copy.save, stored_owner(copy)])
          .to eq([true, [other_org.objid, other_org.objid, true, false, 'refreshed']])
      end
    end

    # Records written before field values were JSON-encoded hold plain
    # strings. A plain string that reads as a JSON number loads as a number
    # ("1e100" as 1.0e+100, "1.50" as 1.5), and the record must still save.
    # The guard pins its WATCH, the read and the write to one pool
    # connection. These examples install a pool of their own with the
    # provider SetupConnectionPool installs, independent of whichever pool
    # the process started with (spec_helper installs one; see
    # tests/lanes/support/datastore_pool.rb); the concurrent writer uses a
    # connection of its own.
    context 'with a connection pool, as after a full boot' do
      include_context 'with a domain connection pool'

      let(:other) { described_class.dbclient.dup }

      after { other.close }

      # Runs +between+ on the other connection after the guard's first read.
      def between_read_and_write(rec, &between)
        reads = 0
        allow(rec).to receive(:stored_identity).and_wrap_original do |read|
          stored = read.call
          between.call if (reads += 1) == 1
          stored
        end
        -> { reads }
      end

      def between_partial_check_and_write(rec, &between)
        attempts = 0
        allow(rec).to receive(:transaction).and_wrap_original do |write, *args, &block|
          between.call if (attempts += 1) == 1
          write.call(*args, &block)
        end
        -> { attempts }
      end

      it 'refuses the save when the record is destroyed in between, and does not store it again' do
        rec   = create
        reads = between_read_and_write(rec) { other.del(rec.dbkey) }

        expect { rec.save }.to raise_error(Onetime::RecordNotFound, 'The custom domain no longer exists')
        expect([rec.exists?, reads.call]).to eq([false, 2])
      ensure
        # The raw DEL left the organization's listing behind; destroy! would
        # have removed it.
        rec&.remove_from_organization_domains(org)
      end

      {
        'save_fields' => ->(rec) { rec.tap { |copy| copy.status = 'stale' }.save_fields(:status) },
        'multi_field_update' => ->(rec) { rec.multi_field_update(status: 'stale') },
        'multi_field_fast_write' => ->(rec) { rec.multi_field_fast_write(status: 'stale') },
        'a fast writer' => ->(rec) { rec.status!('stale') },
      }.each do |writer, write|
        it "refuses #{writer} when the record is removed between the check and write" do
          rec   = create
          attempts = between_partial_check_and_write(rec) { other.del(rec.dbkey) }

          expect { write.call(rec) }.to raise_error(Onetime::RecordNotFound)
          expect([other.exists(rec.dbkey), attempts.call]).to eq([0, 1])
        ensure
          rec&.remove_from_organization_domains(org)
        end
      end

      it 'refuses a partial write when the record moves between the check and write' do
        rec   = create
        attempts = between_partial_check_and_write(rec) do
          other.hset(rec.dbkey, 'org_id', rec.serialize_value('another-org'))
        end

        expect { rec.multi_field_update(status: 'stale') }.to raise_error(Onetime::RecordNotFound)
        expect([reload(rec).org_id, reload(rec).status, attempts.call]).to eq(['another-org', nil, 1])
      end

      it 'refuses atomic_write when the record is removed after the initial check' do
        rec   = create
        reads = 0
        allow(rec).to receive(:stored_identity).and_wrap_original do |read|
          stored = read.call
          other.del(rec.dbkey) if (reads += 1) == 1
          stored
        end

        expect { rec.atomic_write { rec.status = 'stale' } }.to raise_error(Onetime::RecordNotFound)
        expect([other.exists(rec.dbkey), reads]).to eq([0, 2])
      ensure
        rec&.remove_from_organization_domains(org)
      end

      # The removal comes after the check under WATCH and before EXEC: EXEC
      # is discarded, and the retry reads the record again and refuses it.
      it 'refuses atomic_write when the record is removed after the watched check' do
        rec   = create
        reads = 0
        allow(rec).to receive(:stored_identity).and_wrap_original do |read|
          stored = read.call
          other.del(rec.dbkey) if (reads += 1) == 2
          stored
        end

        expect { rec.atomic_write { rec.status = 'stale' } }.to raise_error(Onetime::RecordNotFound)
        expect([other.exists(rec.dbkey), reads]).to eq([0, 3])
      ensure
        rec&.remove_from_organization_domains(org)
      end

      it 'claims a new record on save_if_not_exists! with the pool installed', :aggregate_failures do
        rec = build

        expect(rec.save_if_not_exists!).to be(true)
        expect([reload(rec).display_domain, index.get(ascii_name)]).to eq([unicode_name, rec.identifier])
      end

      it 'refuses save_if_not_exists! on a stored record without changing it', :aggregate_failures do
        rec        = create
        before     = other.hgetall(rec.dbkey)
        rec.status = 'not saved'

        expect { rec.save_if_not_exists! }.to raise_error(Familia::RecordExistsError)
        expect(other.hgetall(rec.dbkey)).to eq(before)
        expect(index.get(ascii_name)).to eq(rec.identifier)
      end

      # rubocop:disable-next RSpec/ExampleLength -- Keep the deletion window and all post-destroy invariants together.
      it 'refuses save_if_not_exists! if destroy! lands after the guard read, without recreating the hash', :aggregate_failures do
        rec   = create
        expect(org.domains.members).to include(rec.identifier)
        expect(described_class::HomepageConfig.exists?(rec.identifier)).to be(true)
        reads = between_read_and_write(rec) do
          # Complete destroy! on a second pooled connection while the first
          # still holds its WATCH. No sleeps or scheduler-dependent race.
          # rubocop:disable-next ThreadSafety/NewThread -- Independent pooled writer, joined before continuing.
          Thread.new { Onetime.with_pinned_dbclient { reload(rec).destroy! } }.value
        end
        allow(rec).to receive(:persist_to_storage).and_call_original

        aggregate_failures do
          expect { rec.save_if_not_exists! }.to raise_error(Familia::RecordExistsError)
          expect([rec.exists?, reads.call, index.get(ascii_name)]).to eq([false, 1, nil])
          expect(org.domains.members).not_to include(rec.identifier)
          expect(described_class::HomepageConfig.exists?(rec.identifier)).to be(false)
          expect(rec).not_to have_received(:persist_to_storage)
        end
      end

      def conflict_after_every_read(rec)
        reads = 0

        allow(rec).to receive(:stored_identity).and_wrap_original do |read|
          stored = read.call
          reads += 1
          other.hset(rec.dbkey, 'updated', reads.to_s)
          stored
        end
        -> { reads }
      end

      [:save, :commit_fields].each do |writer|
        # rubocop:disable-next RSpec/ExampleLength -- Check the failed write and WATCH cleanup on the same pinned connection.
        it "raises after three WATCH conflicts on #{writer}, writes nothing, and clears the WATCH" do
          rec        = create
          rec.status = 'not saved'
          reads      = conflict_after_every_read(rec)

          Onetime.with_pinned_dbclient do |conn|
            aggregate_failures do
              expect { rec.public_send(writer) }
                .to raise_error(Familia::OptimisticLockError, /3 attempts/)
              expect([reads.call, reload(rec).status, index.get(ascii_name)])
                .to eq([3, nil, rec.identifier])
              other.hset(rec.dbkey, 'updated', 'after failure')
              expect(conn.multi { |multi| multi.ping }).to eq(['PONG'])
            end
          end
        end
      end

      # The writes of a transfer and of a domain check read the stored record
      # as a partial write does, once per attempt, after WATCH.
      def conflict_after_every_partial_check(rec)
        checks = 0

        allow(rec).to receive(:refuse_partial_write_of_stale_copy!).and_wrap_original do |check|
          check.call
          checks += 1
          other.hset(rec.dbkey, 'updated', checks.to_s)
        end
        -> { checks }
      end

      # Nothing is written, so the operator is told to try again: the
      # colonel endpoint and the CLI answer Transfer::Busy as a conflict.
      #
      # rubocop:disable-next RSpec/ExampleLength -- Keep caller execution, ownership and audit assertions, and cleanup together.
      it 'stops a transfer before reporting success when the owner write exhausts its WATCH retries' do
        rec         = create
        destination = Onetime::Organization.new(display_name: "Destination #{suffix}").tap(&:save)
        reads       = conflict_after_every_partial_check(rec)
        allow(Onetime::ColonelAuditEvent).to receive(:record)
        operation   = Onetime::Operations::Domains::Transfer.new(
          domain: rec, to_org: destination, actor: 'guard-spec', dry_run: false,
        )

        aggregate_failures do
          expect { operation.call }
            .to raise_error(Onetime::Operations::Domains::Transfer::Busy, /kept changing during the transfer. Try again/)
          expect([reads.call, reload(rec).org_id, described_class.owners.get(rec.identifier), rec.org_id])
            .to eq([3, org.objid, org.objid, org.objid])
          expect(org.domains.members).to include(rec.identifier)
          expect(destination.domains.members).not_to include(rec.identifier)
          expect(Onetime::ColonelAuditEvent).to have_received(:record).with(hash_including(result: :failure))
          expect(Onetime::ColonelAuditEvent).not_to have_received(:record).with(hash_including(result: :success))
        end
      ensure
        rec&.remove_from_organization_domains(destination) if destination
        reload(rec)&.destroy! if rec
        destination&.destroy!
      end

      # The first write of a removal (Domains::Teardown). The competing
      # change is made on a second connection, after the reads under WATCH
      # and before the MULTI.
      describe 'the removal mark' do
        let(:lock) { described_class.vhost_lock(unicode_name) }
        let(:lease) do
          Onetime::Operations::SenderIdentityLease.new(lock, label: 'Domain vhost').tap(&:acquire)
        end
        let(:destination) { Onetime::Organization.new(display_name: "Destination #{suffix}").tap(&:save) }

        after do
          other.del(lock.dbkey)
          destination.destroy! if destination.exists?
        end

        def mark(rec)
          other.hget(rec.dbkey, 'removal_started_at')
        end

        it 'is written under the name lock and taken back under it', :aggregate_failures do
          rec = create

          lease.protect do
            expect([rec.mark_removal_started(lease: lease), mark(rec)]).to match([true, /\A\d+\z/])
            expect(rec.mark_removal_started(lease: lease)).to be(false)
            rec.clear_removal_mark(lease: lease)
            expect(mark(rec)).to be_nil
          end
        end

        it 'is not written when another connection takes the name lock after the token check', :aggregate_failures do
          rec      = create
          attempts = between_partial_check_and_write(rec) { other.set(lock.dbkey, 'successor', ex: 60) }

          expect { lease.protect { rec.mark_removal_started(lease: lease) } }
            .to raise_error(Onetime::Operations::SenderIdentityLease::Lost)
          expect([attempts.call, mark(rec), other.get(lock.dbkey)]).to eq([1, nil, 'successor'])
        end

        it 'is not written to a record another connection moved after the stale-copy check', :aggregate_failures do
          rec      = create
          new_org  = destination.objid # saved here: an EXEC of its own would end the WATCH
          lease.protect do
            between_partial_check_and_write(rec) { other.hset(rec.dbkey, 'org_id', new_org.to_json) }

            expect { rec.mark_removal_started(lease: lease) }.to raise_error(Onetime::RecordNotFound)
            expect([mark(rec), reload(rec).org_id]).to eq([nil, new_org])
          end
        end

        # A removal marks the record on another connection after the transfer
        # read that it has no mark. The transfer's EXEC is discarded and its
        # next attempt finds the mark.
        it 'stops a transfer when another connection writes it after the transfer looked for it', :aggregate_failures do
          rec      = create
          attempts = between_partial_check_and_write(rec) { other.hset(rec.dbkey, 'removal_started_at', '1700000000') }

          expect do
            Onetime::Operations::Domains::Transfer.new(
              domain: rec, to_org: destination, actor: 'guard-spec', dry_run: false,
            ).call
          end.to raise_error(Onetime::Problem, /is being removed/)
          expect([attempts.call, reload(rec).org_id, destination.domains.members]).to eq([1, org.objid, []])
        end
      end

      # rubocop:disable-next RSpec/ExampleLength -- Exercise the real caller and compare its persistence result with stored fields.
      it 'reports verification as not persisted when its save exhausts its WATCH retries' do
        rec                = create
        reads              = conflict_after_every_partial_check(rec)
        previous_resolving = rec.resolving
        strategy           = instance_double(
          Onetime::DomainValidation::BaseStrategy,
          validate_ownership: { validated: true, data: { 'txt' => 'match' } },
          check_status: { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } },
          proves_ownership?: true,
        )
        operation          = Onetime::Operations::VerifyDomain.new(domain: rec, strategy: strategy)
        allow(operation).to receive(:enqueue_favicon_fetch)

        result = operation.call

        aggregate_failures do
          expect(result.persisted).to be(false)
          expect([reads.call, reload(rec).resolving, reload(rec).verified_confirmed_at])
            .to eq([described_class::IdentityGuard::CHECK_ATTEMPTS, previous_resolving, nil])
        end
      end

      # The repair of `domains doctor` takes a record out of the listing of an
      # organization it does not belong to.
      it 'keeps a listing that a move on another connection makes the record\'s own', :aggregate_failures do
        rec      = create
        lister   = Onetime::Organization.new(display_name: "Guard lister #{suffix}").tap(&:save)
        rec.add_to_organization_domains(lister)
        attempts = between_partial_check_and_write(rec) { other.hset(rec.dbkey, 'org_id', lister.objid.to_json) }

        expect { rec.unlist_from_organization(lister) }.to raise_error(Onetime::RecordNotFound)
        expect([attempts.call, lister.domains.members]).to eq([1, [rec.identifier]])
      ensure
        rec&.remove_from_organization_domains(lister) if lister
        lister&.destroy!
      end

      it 'writes again when another writer changed the record in between' do
        rec   = create
        reads = between_read_and_write(rec) { other.hset(rec.dbkey, 'updated', '1') }

        expect([rec.save, reads.call, reload(rec).display_domain]).to eq([true, 2, unicode_name])
      end
    end

    context 'with identity fields stored as plain strings' do
      identity_fields = Onetime::CustomDomain::IdentityGuard::IDENTITY_FIELDS

      def store_identity_as_plain_strings(rec, fields)
        Familia.dbclient.hset(rec.dbkey, fields.to_h { |name| [name.to_s, rec.public_send(name).to_s] })
        reload(rec)
      end

      {
        'an ordinary name' => ->(suffix) { "plain-#{suffix}.example.com" },
        'a second-level label that reads as a number' => ->(suffix) { "x#{suffix}.1e100.net" },
        'a subdomain that reads as a number' => ->(suffix) { "1.50.n#{suffix}.com" },
      }.each do |label, name_for|
        it "saves #{label} and leaves the identity values as they were" do
          legacy        = store_identity_as_plain_strings(create(name_for.call(suffix)), identity_fields)
          before        = identity_fields.map { |name| legacy.public_send(name) }
          legacy.status = 'reviewed'

          expect(legacy.save).to be(true)
          stored = reload(legacy)
          expect([identity_fields.map { |name| stored.public_send(name) }, stored.status]).to eq([before, 'reviewed'])
        end
      end

      it 'passes atomic_write on a name with a label that reads as a number' do
        legacy = store_identity_as_plain_strings(create("x#{suffix}.1e100.net"), identity_fields)

        expect(legacy.atomic_write { legacy.status = 'atomic' }).to be(true)
        expect(reload(legacy).status).to eq('atomic')
      end
    end

    context 'with no ASCII entry (registered before the index existed)' do
      it 'saves a change to other fields and adds no entry' do
        rec        = without_ascii_entry(create)
        rec.status = 'reviewed'

        expect([rec.save, reload(rec).status, index.get(ascii_name)]).to eq([true, 'reviewed', nil])
      end

      it 'migrates a v1 owner to an organization and adds no entry' do
        rec          = without_ascii_entry(create)
        Familia.dbclient.hdel(rec.dbkey, 'org_id')
        # A copy read after the org_id was removed: rec still names the
        # organization, and the guard refuses its writes.
        v1           = reload(rec)
        v1.v1_custid = "owner-#{suffix}@example.com"
        v1.save_fields(:v1_custid)
        legacy       = reload(rec)

        expect(legacy.migrate_to_org!({ "owner-#{suffix}@example.com" => org.objid })).to be(true)
        expect([reload(rec).org_id, index.get(ascii_name)]).to eq([org.objid, nil])
      end
    end
  end

  describe 'partial writes' do
    let(:message) { /can only be written by create! or a full save/ }
    let(:guard_refusal) { /cannot be partially written inside a transaction or pipeline/ }

    it 'refuses save_fields that names an identity field' do
      rec                = create
      rec.display_domain = "other-#{suffix}.com"

      expect { rec.save_fields(:display_domain) }.to raise_error(Onetime::Problem, message)
      expect(reload(rec).display_domain).to eq(unicode_name)
    end

    it 'refuses multi_field_update that names an identity field' do
      rec = create

      expect { rec.multi_field_update(trd: 'www') }.to raise_error(Onetime::Problem, message)
      expect(reload(rec).trd).to eq('')
    end

    it 'refuses multi_field_fast_write that names an identity field' do
      rec = create

      expect { rec.multi_field_fast_write(sld: 'other') }.to raise_error(Onetime::Problem, message)
      expect(reload(rec).sld).to eq(rec.sld)
    end

    %i[display_domain base_domain subdomain trd tld sld org_id].each do |name|
      it "refuses the #{name}! fast writer given a value" do
        rec = create

        expect { rec.public_send(:"#{name}!", 'other') }.to raise_error(Onetime::Problem, message)
        expect(reload(rec).public_send(name)).to eq(rec.public_send(name))
      end
    end

    # org_id moves with a full write (Domains::Transfer), which also updates
    # the listings and the owners index.
    it 'refuses save_fields that names org_id' do
      rec         = create
      copy        = reload(rec)
      copy.org_id = "other-#{suffix}"

      expect { copy.save_fields(:org_id) }.to raise_error(Onetime::Problem, message)
      expect(reload(rec).org_id).to eq(org.objid)
    end

    it 'still reads through a fast writer given no value' do
      rec = create

      expect(rec.display_domain!).to eq(rec.serialize_value(unicode_name))
    end

    it 'passes partial writes of other fields' do
      rec        = create
      rec.status = 'one'
      rec.save_fields(:status)
      rec.multi_field_update(vhost: '{}')
      rec.multi_field_fast_write(favicon_fetch_status: 'PENDING')
      rec.status!('two')

      expect(reload(rec).then { |r| [r.status, r.vhost, r.favicon_fetch_status] }).to eq(['two', '{}', 'PENDING'])
    end

    it 'returns success on both insert and overwrite without extending the deadline', :aggregate_failures do
      rec = reload(create)
      rec.dbclient.expire(rec.dbkey, 300)
      deadline = rec.dbclient.call('PEXPIRETIME', rec.dbkey)

      expect(deadline).to be_positive
      expect(rec.status!('one')).to be(true)
      expect(rec.status!('two')).to be(true)
      expect(rec.status!).to eq(rec.serialize_value('two'))
      expect(reload(rec).status).to eq('two')
      expect(rec.dbclient.call('PEXPIRETIME', rec.dbkey)).to eq(deadline)
    end

    it 'returns success when withdrawing verification and keeps raw reads intact', :aggregate_failures do
      rec = reload(create)

      expect(rec.verified!('yes')).to be(true)
      expect(rec.ownership_verified!).to eq('true')
      expect(rec.ownership_verified!(false)).to be(true)
      expect(rec.verified!(nil)).to eq('false')
      expect(reload(rec).ownership_verified).to be(false)
    end

    # Catch the refusal inside the batch so it still executes. An exception
    # escaping the block would discard even a mistakenly queued command.
    %i[transaction pipelined].each do |mode|
      {
        'save_fields' => ->(rec) { rec.save_fields(:status) },
        'multi_field_update' => ->(rec) { rec.multi_field_update(status: 'queued') },
        'multi_field_fast_write' => ->(rec) { rec.multi_field_fast_write(status: 'queued') },
        'status!' => ->(rec) { rec.status!('queued') },
        'ownership_verified!' => ->(rec) { rec.ownership_verified!(true) },
      }.each do |writer, write|
        it "refuses #{writer} before queuing a write in #{mode}" do
          rec        = reload(create)
          rec.status = 'queued'
          before     = rec.dbclient.hgetall(rec.dbkey)

          described_class.public_send(mode) do
            expect { write.call(rec) }.to raise_error(Familia::OperationModeError, guard_refusal)
          end
          expect(rec.dbclient.hgetall(rec.dbkey)).to eq(before)
        end
      end
    end

    it 'allows a fast write only on the instance running atomic_write' do
      rec   = reload(create)
      other = reload(rec)

      committed = rec.atomic_write do
        rec.ownership_verified!(true)
        expect { other.status!('queued') }.to raise_error(Familia::OperationModeError, guard_refusal)
      end

      expect(committed).to be(true)
      expect(reload(rec).then { |r| [r.ownership_verified, r.status] }).to eq([true, nil])
    end

    %i[multi_field_update multi_field_fast_write].each do |writer|
      it "preserves updates and deletions through #{writer} in the same instance's atomic_write" do
        rec = reload(create)
        rec.status!('old')
        rec.vhost!('previous')

        committed = rec.atomic_write do
          rec.public_send(writer, status: 'new', vhost: nil, update_expiration: false)
        end

        expect(committed).to be(true)
        expect(reload(rec).then { |r| [r.status, r.vhost] }).to eq(['new', nil])
      end
    end

    it 'rejects an identifier change before a nested fast write can alter its lookup' do
      rec = reload(create)
      extid = rec.extid

      expect { rec.atomic_write { rec.multi_field_fast_write(extid: 'replacement') } }
        .to raise_error(ArgumentError, /identifier/)
      expect(described_class.find_by_extid(extid).identifier).to eq(rec.identifier)
    end
  end

  describe 'atomic_write' do
    it 'passes a change to other fields' do
      rec = create

      expect(rec.atomic_write { rec.status = 'atomic' }).to be(true)
      expect(reload(rec).status).to eq('atomic')
    end

    it 'refuses an identity change made in its block, and writes nothing from the block' do
      rec = create

      expect do
        rec.atomic_write do
          rec.status = 'atomic'
          rec.trd    = 'www'
        end
      end.to raise_error(Onetime::Problem, 'The domain name of a custom domain cannot be changed')
      expect(reload(rec).then { |r| [r.status, r.trd] }).to eq([nil, ''])
    end

    it 'refuses a record that is not stored yet' do
      rec = build

      expect { rec.atomic_write { rec.status = 'atomic' } }.to raise_error(Onetime::Problem, /not atomic_write/)
      expect([rec.exists?, index.get(ascii_name)]).to eq([false, nil])
    end
  end

  # VerifyDomain creates and deletes a name's virtual host under this lock,
  # so every spelling of one DNS name must share it.
  describe '.vhost_lock' do
    it 'uses one key for the Unicode, decomposed, upper-case and A-label spellings' do
      spellings = [unicode_name, unicode_name.unicode_normalize(:nfd), unicode_name.upcase, ascii_name]

      expect(spellings.map { |name| described_class.vhost_lock(name).dbkey }.uniq)
        .to eq([described_class.vhost_lock(ascii_name).dbkey])
    end

    # Only a record stored before names were checked can carry such a name.
    # Removing, moving and verifying it all start by taking this lock.
    it 'gives a name with no A-label form a key of its own instead of raising', :aggregate_failures do
      names = ['', "#{'a' * 64}.example.com", "bad-\xFF.example.com"]
      keys  = names.map { |name| described_class.vhost_lock(name).dbkey }

      expect(keys.uniq.size).to eq(3)
      expect(names.map { |name| described_class.vhost_lock(name).dbkey }).to eq(keys)
      expect([nil, "bad-\xFF.example.com".b].map { |name| described_class.vhost_lock(name).dbkey })
        .to eq([keys.first, keys.last])
      expect(keys).not_to include(described_class.vhost_lock(ascii_name).dbkey)
    end

    # The key of such a name is longer than a DNS label, so no name that
    # does convert can be given the same key.
    it 'keeps the key of an unconvertible name apart from every convertible name' do
      key  = described_class.vhost_lock('').dbkey
      name = key.split('domain:vhost:', 2).last

      expect { described_class.ascii_display_domain(name) }
        .to raise_error(Onetime::DomainValidation::AsciiHostname::ConversionError)
    end
  end
end
# rubocop:enable RSpec/SpecFilePathFormat

# spec/unit/onetime/operations/verify_domain_lookup_order_spec.rb
#
# frozen_string_literal: true

# Onetime::Operations::VerifyDomain and two checks of one domain that overlap
# (the scheduled refresh and a click on Verify, or two clicks).
#
# A check looks the TXT record up before it takes the name lock, so the check
# that saves last need not be the one that looked up last. The one that
# looked up last decides, whichever saves first: ownership is verified
# because the newest TXT lookup passed, and not verified because it failed.
#
# Here the newer check runs to its end while the older one waits for its own
# lookup, so the older one always saves last. Real datastore: the comparison
# is made in the write, on what is stored.

require 'spec_helper'
require 'securerandom'
require 'onetime/operations/verify_domain'

RSpec.describe Onetime::Operations::VerifyDomain, :datastore do
  include ConcurrentConfigWriterHelpers
  include LegacyCustomDomainRecords

  let(:model) { Onetime::CustomDomain }
  let(:suffix) { SecureRandom.hex(4) }
  let(:org) { Onetime::Organization.new(display_name: "Lookup order #{suffix}").tap(&:save) }
  let(:rec) { model.create!("lookup-order-#{suffix}.com", org.objid) }
  let(:day) { 86_400 }
  # ownership_verified and verified_by_override, as #ownership returns them.
  let(:verified) { [true, false] }
  let(:not_verified) { [false, false] }
  let(:by_override) { [true, true] }

  after do
    reload&.destroy!
    org.destroy! if org.exists?
  end

  def reload
    model.find_by_identifier(rec.identifier)
  end

  # Stores fields the way an earlier check or an operator left them.
  def given(**fields)
    reload.tap { |copy| fields.each { |name, value| copy.public_send(:"#{name}=", value) } }.save
  end

  def txt(outcome)
    {
      pass: { validated: true, message: 'TXT record matches', data: { 'txt' => 'match' } },
      fail: { validated: false, message: 'TXT record not found', data: { 'txt' => 'none' } },
      unknown: { validated: nil, indeterminate: true, message: 'SERVFAIL', data: { 'txt' => 'servfail' } },
      passthrough: { validated: true, message: 'External validation (passthrough mode)', mode: 'passthrough' },
    }.fetch(outcome)
  end

  # A strategy whose lookup runs the block (another check, an operator's
  # change) before it answers.
  def strategy(outcome, **overrides, &during_lookup)
    double = instance_double(
      Onetime::DomainValidation::BaseStrategy,
      check_status: { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } },
      proves_ownership?: outcome != :passthrough,
      **overrides,
    )
    allow(double).to receive(:validate_ownership) do
      during_lookup&.call
      txt(outcome)
    end
    double
  end

  def check(outcome, **overrides, &)
    described_class.new(domain: reload, strategy: strategy(outcome, **overrides, &)).call
  end

  # The older check loads the record and starts its lookup, the newer one
  # looks up, answers and saves, and then the older one saves.
  #
  # @return [Array(Result, Result)] of the older and of the newer check
  def overlap(older:, newer:)
    later                 = nil
    [check(older) { later = check(newer) }, later]
  end

  def ownership
    stored = reload
    [stored.ownership_verified == true, stored.verified_by_override == true]
  end

  describe 'what is stored' do
    it 'is the pass, for an older fail saved after a newer pass', :aggregate_failures do
      older, newer = overlap(older: :fail, newer: :pass)

      expect(ownership).to eq(verified)
      expect([older.persisted, older.demoted?, older.current_state]).to eq([false, false, :verified])
      expect([newer.persisted, newer.dns_outcome]).to eq([true, :validated])
    end

    it 'is the fail, for an older pass saved after a newer fail', :aggregate_failures do
      given(ownership_verified: true, resolving: true)
      older, newer = overlap(older: :pass, newer: :fail)

      expect(ownership).to eq(not_verified)
      expect([older.persisted, older.current_state]).to eq([false, :resolving])
      expect([newer.persisted, newer.demoted?]).to eq([true, true])
      expect(reload.verified_confirmed_at).to be_nil
    end

    # Two lookups the datastore gave one time cannot be put in order.
    [[:pass, :fail], [:fail, :pass]].each do |older, newer|
      it "is the fail, for a #{older} saved after a #{newer} with the same lookup time" do
        allow(model).to receive(:datastore_microseconds).and_return(model.datastore_microseconds)
        overlap(older: older, newer: newer)

        expect(ownership).to eq(not_verified)
      end
    end

    it 'is the pass of a single check, over a fail stored without a lookup time' do
      given(ownership_verified: false, resolving: true)

      expect([check(:pass).persisted, ownership]).to eq([true, verified])
    end

    it 'is the fail of a single check, over a pass stored without a lookup time' do
      given(ownership_verified: true, resolving: true)

      expect([check(:fail).persisted, ownership]).to eq([true, not_verified])
    end

    it 'is the result of each check in turn, when they do not overlap' do
      expect([:pass, :fail, :pass, :fail].map { |outcome| check(outcome) && ownership })
        .to eq([verified, not_verified, verified, not_verified])
    end

    it 'has the status the older check read, which is not a TXT result', :aggregate_failures do
      later = nil
      check(:fail, check_status: { ready: false, has_ssl: false, is_resolving: false, data: { 'status' => 'DNS_INCORRECT' } }) do
        later = check(:pass)
      end

      expect(later.current_state).to eq(:verified)
      expect([ownership, reload.resolving, reload.parse_vhost['status']]).to eq([verified, false, 'DNS_INCORRECT'])
    end
  end

  # Without this a pass saved last would clear the override, and the record
  # would read verified by a TXT record the newest lookup did not find.
  context 'with an operator override' do
    before { given(ownership_verified: true, verified_by_override: true, resolving: true) }

    it 'keeps it through a failed check, as before', :aggregate_failures do
      expect(check(:fail)).to have_attributes(persisted: true, dns_outcome: :override_held)
      expect(ownership).to eq(by_override)
    end

    it 'clears it with a pass, as before' do
      expect([check(:pass).persisted, ownership]).to eq([true, verified])
    end

    it 'keeps it for an older pass saved after a newer fail', :aggregate_failures do
      older, newer = overlap(older: :pass, newer: :fail)

      expect(ownership).to eq(by_override)
      expect([older.persisted, newer.dns_outcome]).to eq([false, :override_held])

      check(:fail)
      expect(ownership).to eq(by_override)
    end

    it 'clears it with the newer pass, for an older fail saved after it' do
      overlap(older: :fail, newer: :pass)

      expect(ownership).to eq(verified)
    end
  end

  # A check stores what its lookup changes on the record as it is stored
  # now. It loaded its copy before the lookup, so a save of that copy would
  # put back what the operator changed since.
  context 'when an operator changes the override during a lookup' do
    def set_override = given(ownership_verified: true, verified_by_override: true)
    def remove_override = given(ownership_verified: false, verified_by_override: false)

    it 'keeps an override set during a failing one', :aggregate_failures do
      result = check(:fail) { set_override }

      expect(ownership).to eq(by_override)
      expect(result.dns_outcome).to eq(:override_held)
    end

    it 'keeps an override set during one without an answer, also when the confirmation window ran out', :aggregate_failures do
      check(:unknown) { set_override }
      expect(ownership).to eq(by_override)

      remove_override
      given(ownership_verified: true, verified_unconfirmed_since: Familia.now.to_i - (8 * day))
      result = check(:unknown) { set_override }
      expect([ownership, result.confirmation_expired]).to eq([by_override, false])
    end

    it 'keeps an override set after a newer pass, for an older pass saved after it' do
      check(:pass) do
        check(:pass)
        set_override
      end

      expect(ownership).to eq(by_override)
    end

    it 'clears an override set during a passing one, as before' do
      check(:pass) { set_override }

      expect(ownership).to eq(verified)
    end

    # The passthrough policy verifies and leaves an override in place. One set
    # during its check is the operator's too.
    it 'keeps an override set during one under the passthrough policy' do
      check(:passthrough) { set_override }

      expect(ownership).to eq(by_override)
    end

    it 'does not put back an override removed during a failing one', :aggregate_failures do
      set_override
      result = check(:fail) { remove_override }

      expect(ownership).to eq(not_verified)
      expect([result.persisted, result.dns_outcome]).to eq([true, :failed])
    end

    it 'does not put back an override removed during one without an answer' do
      set_override
      check(:unknown) { remove_override }

      expect(ownership).to eq(not_verified)
    end

    # The pass verifies the domain by itself, as the next check would.
    it 'verifies with a pass, although the override was removed during it, as before' do
      set_override
      check(:pass) { remove_override }

      expect(ownership).to eq(verified)
    end
  end

  # The lock's TTL ran out after the last check of the lease and before the
  # write. Another change may have the name by then.
  context 'when the check lost the name lock before its save' do
    let(:lock) { model.vhost_lock(rec.display_domain) }

    after { model.dbclient.del(lock.dbkey) }

    # Runs the block right after the check of the lease that comes before the
    # save (the second one; SenderIdentityLease#protect makes the first).
    def after_last_lease_check
      allow(Onetime::Operations::SenderIdentityLease).to receive(:new).and_wrap_original do |original, *args, **options|
        original.call(*args, **options).tap do |lease|
          checks = 0
          allow(lease).to receive(:check!).and_wrap_original do |check|
            check.call.tap { yield if (checks += 1) == 2 }
          end
        end
      end
    end

    def stored_fields
      model.dbclient.hgetall(rec.dbkey)
    end

    # A status that differs from the stored one, so a write of it shows.
    def check_status_unlike_stored(outcome, &)
      check(outcome, check_status: { ready: false, has_ssl: false, is_resolving: false, data: { 'status' => 'DNS_INCORRECT' } }, &)
    end

    { 'expired' => nil, 'taken by another change' => 'successor' }.each do |label, token|
      context "with the lock #{label}" do
        before { given(ownership_verified: true, resolving: true) }

        def change_lock(token)
          token ? model.dbclient.set(lock.dbkey, token) : model.dbclient.del(lock.dbkey)
        end

        # Not the confirmation either: it would keep the domain verified for
        # longer.
        [false, true].each do |stored|
          it "stores nothing of a pass while the record says #{stored ? '' : 'not '}verified", :aggregate_failures do
            given(ownership_verified: stored, verified_unconfirmed_since: stored ? Familia.now.to_i - day : nil)
            before = stored_fields
            after_last_lease_check { change_lock(token) }

            result = check(:pass)

            expect(stored_fields).to eq(before)
            expect([result.persisted, result.error]).to match([false, /lock lost/])
            expect(model.dbclient.get(lock.dbkey)).to eq(token)
          end
        end

        it 'clears an override that was set during a check that passes' do
          after_last_lease_check { change_lock(token) }
          result = check(:pass) { given(ownership_verified: true, verified_by_override: true) }

          expect([ownership, result.persisted, result.error]).to eq([verified, true, nil])
        end

        # The ownership fields, as by a check that finds the lock busy, and that
        # the domain does not resolve.
        it 'withdraws the verification with a fail, and stores no virtual host', :aggregate_failures do
          after_last_lease_check { change_lock(token) }

          result = check_status_unlike_stored(:fail)

          expect([ownership, reload.resolving, reload.vhost]).to eq([not_verified, false, nil])
          expect(result.is_resolving).to be(false)
          expect(result).to have_attributes(persisted: true, error: nil, dns_outcome: :failed, demoted?: true, vhost_check_skipped: true)
          expect(model.dbclient.get(lock.dbkey)).to eq(token)
        end

        it 'withdraws it without an answer, once the confirmation window ran out', :aggregate_failures do
          given(verified_unconfirmed_since: Familia.now.to_i - (8 * day))
          after_last_lease_check { change_lock(token) }

          result = check_status_unlike_stored(:unknown)

          expect([ownership, reload.resolving, reload.vhost]).to eq([not_verified, false, nil])
          expect(result).to have_attributes(persisted: true, error: nil, dns_outcome: :confirmation_expired, demoted?: true)
        end

        # The ACME permission endpoint reads `resolving`. The pass itself is
        # still not stored.
        [:pass, :passthrough].each do |outcome|
          it "stores that the domain does not resolve, and nothing else, for a check with the result #{outcome}", :aggregate_failures do
            before = stored_fields.except('resolving', 'resolving_read_at', 'updated')
            after_last_lease_check { change_lock(token) }

            result = check_status_unlike_stored(outcome)

            expect(reload.resolving).to be(false)
            expect(stored_fields.except('resolving', 'resolving_read_at', 'updated')).to eq(before)
            expect([result.persisted, result.error]).to match([false, /lock lost/])
          end
        end
      end
    end

    # Of two reads of the status, the later one says whether the domain
    # resolves.
    context 'when the check read that the domain does not resolve' do
      before { given(ownership_verified: true, resolving: true) }

      def lose_lock_before_save
        lost = false
        after_last_lease_check do
          next if lost

          lost = true
          model.dbclient.del(lock.dbkey)
          yield if block_given?
        end
      end

      it 'stores that over what an earlier read or an operator stored during the lookup' do
        stored = [-> { check(:unknown) }, -> { given(resolving: true) }].map do |change|
          given(resolving: false)
          lose_lock_before_save
          check_status_unlike_stored(:unknown, &change)
          reload.resolving
        end

        expect(stored).to eq([false, false])
      end

      it 'leaves what a later read found, stored before the save', :aggregate_failures do
        lose_lock_before_save { check(:unknown) }
        result = check_status_unlike_stored(:fail)

        expect([reload.resolving, reload.parse_vhost['status'], ownership]).to eq([true, 'ACTIVE_SSL', not_verified])
        expect([result.persisted, result.is_resolving]).to eq([true, nil])
      end

      it 'leaves what a later read found, stored during its own' do
        provider = strategy(:fail)
        allow(provider).to receive(:check_status) do
          model.dbclient.del(lock.dbkey)
          check(:unknown)
          { ready: false, has_ssl: false, is_resolving: false, data: { 'status' => 'DNS_INCORRECT' } }
        end
        described_class.new(domain: reload, strategy: provider).call

        expect([reload.resolving, ownership]).to eq([true, not_verified])
      end

      # As for a lookup time (see below).
      it 'ignores a stored read time that is ahead of the datastore clock' do
        given(resolving_read_at: model.datastore_microseconds + (day * 1_000_000))
        lose_lock_before_save
        check_status_unlike_stored(:fail)

        expect(reload.resolving).to be(false)
      end
    end

    # The provider's answer took longer than the lock lasts. The check of the
    # lease before the save finds that.
    def check_losing_lock_in_status_read(outcome, &)
      provider = strategy(outcome, &)
      allow(provider).to receive(:check_status) do
        model.dbclient.del(lock.dbkey)
        { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } }
      end
      described_class.new(domain: reload, strategy: provider).call
    end

    it 'withdraws the verification with a fail when the lock ran out during the status read', :aggregate_failures do
      given(ownership_verified: true, resolving: true)
      result = check_losing_lock_in_status_read(:fail)

      expect([ownership, reload.vhost]).to eq([not_verified, nil])
      expect(result).to have_attributes(persisted: true, error: nil, demoted?: true)
    end

    it 'leaves what a newer lookup found', :aggregate_failures do
      older = check_losing_lock_in_status_read(:fail) { check(:pass) }

      expect(ownership).to eq(verified)
      expect([older.persisted, older.error]).to match([false, /lock lost/])
    end

    # The copy was loaded before the revocation, so it still says verified.
    [:pass, :passthrough].each do |outcome|
      it "leaves a verification that an operator removed during a check with the result #{outcome}", :aggregate_failures do
        given(ownership_verified: true, resolving: true)
        result = check_losing_lock_in_status_read(outcome) { given(ownership_verified: false, verified_by_override: false) }

        expect(ownership).to eq(not_verified)
        expect([result.persisted, result.error]).to match([false, /lock lost/])
      end
    end

    it 'leaves an override with a fail, and clears it with a pass' do
      given(ownership_verified: true, verified_by_override: true)

      expect([check_losing_lock_in_status_read(:fail).dns_outcome, ownership]).to eq([:override_held, by_override])
      expect([check_losing_lock_in_status_read(:pass).dns_outcome, ownership]).to eq([:validated, verified])
    end
  end

  # ConfirmationWindow: an indeterminate check withdraws a verification
  # that no check confirmed for longer than MAX_AGE.
  context 'with the confirmation window open' do
    let(:now) { Familia.now.to_i }

    def window
      stored = reload
      [stored.ownership_verified == true, stored.verified_unconfirmed_since]
    end

    def unconfirmed_for(days)
      given(ownership_verified: true, resolving: true, verified_unconfirmed_since: now - (days * day))
    end

    it 'withdraws once it ran out, and starts it when there is none, as before', :aggregate_failures do
      unconfirmed_for(8)
      expect(check(:unknown)).to have_attributes(persisted: true, dns_outcome: :confirmation_expired, demoted?: true)
      expect(window).to eq([false, nil])

      given(ownership_verified: true)
      check(:unknown)
      expect(window).to match([true, a_value_within(5).of(now)])
    end

    it 'does not withdraw what a newer lookup confirmed', :aggregate_failures do
      unconfirmed_for(8)
      older, = overlap(older: :unknown, newer: :pass)

      expect(window).to eq([true, nil])
      expect([older.confirmation_expired, older.demoted?, older.dns_outcome]).to eq([false, false, :indeterminate])
    end

    # The copy was loaded before the pass was stored, so it still says that
    # the domain is not verified. No answer changes nothing, whichever of the
    # two looked up last.
    it 'does not withdraw what the passthrough policy verified during the lookup' do
      given(ownership_verified: true, verified_unconfirmed_since: Familia.now.to_i - (8 * day))
      check(:unknown) { check(:passthrough) }

      expect(ownership).to eq(verified)
    end

    it 'does not replace a pass stored since the copy was loaded', :aggregate_failures do
      overlap(older: :unknown, newer: :pass)
      expect(window).to eq([true, nil])

      given(ownership_verified: false)
      copy = reload
      check(:pass)
      described_class.new(domain: copy, strategy: strategy(:unknown)).call
      expect(window).to match([true, a_value_within(5).of(now)])
    end

    it 'leaves a newer fail as it is, with the window open and once it ran out', :aggregate_failures do
      [1, 8].each do |days|
        unconfirmed_for(days)
        overlap(older: :unknown, newer: :fail)

        expect(window).to eq([false, nil])
      end
    end

    # The newer check got no answer and started the window. An older pass
    # says nothing about the time since.
    context 'when a newer check started it' do
      let(:lock) { model.vhost_lock(rec.display_domain) }

      before { given(ownership_verified: true, resolving: true) }
      after { model.dbclient.del(lock.dbkey) }

      [:pass, :passthrough].each do |outcome|
        it "keeps it through an older check with the result #{outcome}, with the name lock or without" do
          left = [false, true].map do |busy|
            given(verified_unconfirmed_since: nil)
            check(outcome) do
              check(:unknown)
              model.dbclient.set(lock.dbkey, 'another change') if busy
            end
            window
          end

          expect(left).to all(match([true, a_value_within(5).of(now)]))
        end

        # The copy was loaded before the window started, and looked up after.
        it "ends it with a later check with the result #{outcome}, with the name lock or without" do
          [false, true].each do |busy|
            copy = reload
            check(:unknown)
            model.dbclient.set(lock.dbkey, 'another change') if busy
            expect { described_class.new(domain: copy, strategy: strategy(outcome)).call }
              .to change { [window, reload.unconfirmed_lookup_at] }
              .from(match([[true, a_value_within(5).of(now)], Integer])).to([[true, nil], nil])
          end
        end
      end

      it 'ends it with an older fail, which leaves nothing to withdraw' do
        overlap(older: :fail, newer: :unknown)

        expect([window, reload.unconfirmed_lookup_at]).to eq([[false, nil], nil])
      end

      it 'ends it with a pass when its lookup time is ahead of the datastore clock' do
        check(:unknown)
        given(unconfirmed_lookup_at: model.datastore_microseconds + (day * 1_000_000))
        check(:pass)

        expect(window).to eq([true, nil])
      end
    end

    # An indeterminate lookup decides nothing about the TXT record, so it
    # does not outrank a result that does.
    it 'does not keep an older result from being stored after an indeterminate one', :aggregate_failures do
      unconfirmed_for(1)
      older, = overlap(older: :fail, newer: :unknown)
      expect([older.persisted, window]).to eq([true, [false, nil]])

      older, = overlap(older: :pass, newer: :unknown)
      expect([older.persisted, window]).to eq([true, [true, nil]])
    end
  end

  # The provider has no virtual host yet. The check creates one and stores
  # it, then reads the status again and stores its result.
  #
  # @param stored [#call, nil] called at that second read, when the virtual
  #   host is stored and the result is not
  # @yield while the provider creates the virtual host
  # @return [Result]
  def check_with_vhost_request(outcome, stored: nil)
    created  = false
    provider = strategy(outcome)
    allow(provider).to receive(:check_status) do
      stored&.call if created
      created ? { ready: false, data: { 'status' => 'PENDING' } } : { ready: false, message: 'Error: Could not find Virtual Host: example' }
    end
    allow(provider).to receive(:request_certificate) do
      yield
      created = true
      { status: 'requested', message: 'Virtual host created', data: { 'status' => 'PENDING' } }
    end
    described_class.new(domain: reload, strategy: provider).call
  end

  it 'does not put back an override removed while the virtual host is created', :aggregate_failures do
    given(ownership_verified: true, verified_by_override: true)
    seen   = nil
    stored = -> { seen = [ownership, reload.parse_vhost['status']] }
    check_with_vhost_request(:fail, stored: stored) { given(ownership_verified: false, verified_by_override: false) }

    expect(seen).to eq([not_verified, 'PENDING'])
    expect(ownership).to eq(not_verified)
  end

  # A check that finds the name lock busy stores the TXT result alone. The
  # one that has the lock saves the virtual host the provider created, and
  # then its own result.
  context 'when the newer check finds the name lock busy' do
    # @return [Array(Result, Result)] of the older and of the newer check
    def overlap_with_vhost_request(older:, newer:, stored: nil)
      later                                                    = nil
      [check_with_vhost_request(older, stored: stored) { later = check(newer) }, later]
    end

    it 'keeps the newer fail through both saves of the older pass', :aggregate_failures do
      older, newer = overlap_with_vhost_request(older: :pass, newer: :fail)

      expect(newer).to have_attributes(persisted: true, vhost_check_skipped: true)
      expect([ownership, older.persisted, reload.parse_vhost['status']]).to eq([not_verified, false, 'PENDING'])
    end

    it 'stores the virtual host without the ownership fields of the older copy' do
      given(ownership_verified: true, verified_by_override: true)
      seen                                                                     = nil
      overlap_with_vhost_request(older: :fail, newer: :pass, stored: -> { seen = [ownership, reload.parse_vhost['status']] })

      expect(seen).to eq([verified, 'PENDING'])
    end
  end

  # A save refuses a record whose name the index gives to another record.
  # Verifying one must not make it count as its organization's domain.
  context 'when the name index gives the name to another record' do
    let(:name) { "shared-#{suffix}.com" }
    let!(:shadow_id) { write_legacy_custom_domain(name, org_id: org.objid, fields: { 'txt_validation_value' => 'v' }) }
    let!(:indexed_id) { write_legacy_custom_domain(name, org_id: org.objid) }

    after { [shadow_id, indexed_id].each { |id| remove_legacy_custom_domain(id, name) } }

    def check_shadow(outcome)
      result = described_class.new(domain: model.find_by_identifier(shadow_id), strategy: strategy(outcome)).call
      stored = model.find_by_identifier(shadow_id)
      [result.persisted, stored.ownership_verified, stored.verified_confirmed_at, stored.resolving, stored.vhost]
    end

    it 'stores the flag of a pass, and neither a confirmation nor a status' do
      expect(check_shadow(:pass)).to eq([false, true, nil, nil, nil])
      expect(model.display_domain_index.get(name)).to eq(indexed_id)
    end

    it 'withdraws the flag on a fail' do
      check_shadow(:pass)

      expect(check_shadow(:fail)).to eq([false, false, nil, nil, nil])
    end
  end

  it 'adds the name to the index when it is missing, as a save does' do
    model.display_domain_index.remove_field(rec.display_domain)
    check(:pass)

    expect(model.display_domain_index.get(rec.display_domain)).to eq(rec.identifier)
  end

  # The ACME permission endpoint reads `resolving`. A status read that failed
  # knows nothing about it.
  it 'keeps what was stored about `resolving` during a check that could not tell' do
    failed_read = { ready: false, has_ssl: nil, is_resolving: nil, message: 'timeout' }
    after_check = [true, false].map do |value|
      given(resolving: !value)
      check(:unknown, check_status: failed_read) { given(resolving: value) }
      reload.resolving
    end

    expect(after_check).to eq([true, false])
  end

  # The verify endpoints answer with the copy when the result was stored.
  it 'leaves its copy with what is stored about `resolving` when it could not tell', :aggregate_failures do
    given(resolving: false)
    copy        = reload
    failed_read = { ready: false, has_ssl: nil, is_resolving: nil, message: 'timeout' }
    result      = described_class.new(
      domain: copy,
      strategy: strategy(:unknown, check_status: failed_read) { given(resolving: true) },
    ).call

    expect(result.persisted).to be(true)
    expect([copy.resolving, reload.resolving]).to eq([true, true])
  end

  # The pages show the stored virtual host as out of date while this is set.
  it 'leaves its copy with what is stored about the last status read when it found the name lock busy' do
    given(vhost_fetch_failed_at: Familia.now.to_i - 60)
    copy = reload
    lock = model.vhost_lock(rec.display_domain)
    described_class.new(domain: copy, strategy: strategy(:unknown) do
      check(:unknown)
      model.dbclient.set(lock.dbkey, 'another change')
    end).call

    expect([copy.parse_vhost['status'], copy.vhost_fetch_failed_at]).to eq(['ACTIVE_SSL', nil])
  ensure
    model.dbclient.del(lock.dbkey) if lock
  end

  it 'stores nothing for a record moved to another organization between the lookup and the save', :aggregate_failures do
    other  = Onetime::Organization.new(display_name: "Moved to #{suffix}").tap(&:save)
    result = check(:pass) { reload.move_to_organization(other.objid) { nil } }

    expect([result.persisted, result.error, ownership]).to eq([false, nil, not_verified])
    expect(reload.org_id).to eq(other.objid)
  ensure
    reload&.destroy!
    other&.destroy!
  end

  it 'stores nothing for a record removed between the lookup and the save', :aggregate_failures do
    result = check(:pass) { reload.destroy! }

    expect([result.persisted, result.error]).to eq([false, nil])
    expect(model.dbclient.exists(rec.dbkey)).to eq(0)
  end

  # Passthrough looks nothing up: its answer is the operator's policy, and no
  # lookup stands behind it.
  context 'with a strategy that checks no TXT record' do
    def accept_by_policy = check(:pass, proves_ownership?: false)

    it 'does not compare, and clears the time of the lookup its answer replaces', :aggregate_failures do
      check(:fail)
      expect(reload.ownership_lookup_at).to be_positive

      accept_by_policy
      expect([reload.ownership_lookup_at, ownership]).to eq([nil, verified])
    end

    # The time of the failed lookup must not protect the policy's answer from
    # an older lookup that failed too.
    it 'does not keep its answer over a fail of a lookup that was running' do
      result = check(:fail) do
        check(:fail)
        accept_by_policy
      end

      expect([result.persisted, ownership]).to eq([true, not_verified])
    end
  end

  # A clock set back, or a restored backup, would otherwise keep a domain
  # verified until the clock caught up.
  it 'ignores a stored lookup time that is ahead of the datastore clock' do
    given(ownership_verified: true, resolving: true, ownership_lookup_at: model.datastore_microseconds + (day * 1_000_000))

    expect([check(:fail).persisted, ownership]).to eq([true, not_verified])
  end

  it 'forgets the times of the earlier owner when an orphaned record is adopted' do
    [:pass, :unknown].each { |outcome| check(outcome) }
    times = ->(record) { [record.ownership_lookup_at, record.unconfirmed_lookup_at, record.resolving_read_at] }
    copy  = reload.tap(&:reset_verification_for_adoption)

    expect([times.call(reload), times.call(copy)]).to match([[Integer, Integer, Integer], [nil, nil, nil]])
  end

  # The other check stores its result after this one compared the times and
  # before its EXEC. Redis discards the EXEC, and the next attempt compares
  # with what is stored now.
  it 'compares again when a newer result is stored between the comparison and the write', :aggregate_failures do
    copy     = reload
    attempts = 0
    allow(copy).to receive(:transaction).and_wrap_original do |write, *args, &block|
      as_concurrent_writer { check(:fail) } if (attempts += 1) == 1
      write.call(*args, &block)
    end

    result = described_class.new(domain: copy, strategy: strategy(:pass)).call

    expect([attempts, result.persisted, ownership]).to eq([2, false, not_verified])
  end

  # Other writers of the record (its brand, its favicon) say nothing about
  # ownership, and must not keep a check from withdrawing it.
  context 'when the record changes at each attempt to save' do
    # @return [Array(Integer, Result)] attempts made, and the result
    def check_while_record_changes(outcome, times:)
      copy     = reload
      attempts = 0
      allow(copy).to receive(:transaction).and_wrap_original do |write, *args, &block|
        attempts += 1
        as_concurrent_writer { model.dbclient.hset(rec.dbkey, 'updated', attempts.to_s) } if attempts <= times
        write.call(*args, &block)
      end
      result   = described_class.new(domain: copy, strategy: strategy(outcome)).call
      [attempts, result]
    end

    before { given(ownership_verified: true, resolving: true) }

    it 'withdraws the verification with a fail, with its status', :aggregate_failures do
      attempts, result = check_while_record_changes(:fail, times: 20)

      expect([attempts, result.persisted, result.demoted?]).to eq([21, true, true])
      expect([ownership, reload.parse_vhost['status']]).to eq([not_verified, 'ACTIVE_SSL'])
    end

    it 'withdraws it without an answer, once the confirmation window ran out' do
      given(verified_unconfirmed_since: Familia.now.to_i - (8 * day))
      _, result = check_while_record_changes(:unknown, times: 20)

      expect([result.dns_outcome, result.persisted, ownership]).to eq([:confirmation_expired, true, not_verified])
    end

    # The answer says that nothing was saved. The next check decides.
    it 'stores nothing when that never ends' do
      attempts, result = check_while_record_changes(:fail, times: Float::INFINITY)

      expect([attempts, result.persisted, ownership]).to eq([model::IdentityGuard::CHECK_ATTEMPTS, false, verified])
    end
  end

  # Memory follows the datastore: a write that did not go through leaves the
  # copy the caller has as it was loaded.
  it 'leaves the copy as it was when the write fails', :aggregate_failures do
    copy = reload
    allow(copy).to receive(:transaction).and_raise(Redis::CannotConnectError)

    result = described_class.new(domain: copy, strategy: strategy(:pass)).call

    expect([result.persisted, result.current_state, result.changed?]).to eq([false, :pending, false])
    expect([copy.ownership_verified == true, copy.resolving == true, copy.vhost]).to eq([false, false, nil])
  end
end

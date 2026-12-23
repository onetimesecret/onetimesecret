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
    }.fetch(outcome)
  end

  # A strategy whose lookup runs the block (another check, an operator's
  # change) before it answers.
  def strategy(outcome, **overrides, &during_lookup)
    double = instance_double(
      Onetime::DomainValidation::BaseStrategy,
      check_status: { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } },
      proves_ownership?: true,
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
    end

    it 'clears it with the newer pass, for an older fail saved after it' do
      overlap(older: :fail, newer: :pass)

      expect(ownership).to eq(verified)
    end
  end

  it 'keeps an override the operator set during a failing lookup', :aggregate_failures do
    result = check(:fail) { given(ownership_verified: true, verified_by_override: true) }

    expect(ownership).to eq(by_override)
    expect(result.dns_outcome).to eq(:override_held)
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

    it 'leaves a newer fail as it is' do
      unconfirmed_for(8)
      overlap(older: :unknown, newer: :fail)

      expect(window).to eq([false, nil])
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

  # A check that finds the name lock busy stores the TXT result alone. The
  # one that has the lock saves the virtual host the provider created, and
  # then its own result.
  context 'when the newer check finds the name lock busy' do
    let(:not_found) { { ready: false, message: 'Error: Could not find Virtual Host: example' } }

    # The status is read before the virtual host is created and again after
    # it was stored; +stored+ sees the record at that second read.
    #
    # @return [Array(Result, Result)] of the older and of the newer check
    def overlap_with_vhost_request(older:, newer:, &stored)
      later    = nil
      provider = strategy(older)
      allow(provider).to receive(:check_status) do
        later ? { ready: false, data: { 'status' => 'PENDING' } }.tap { stored&.call } : not_found
      end
      allow(provider).to receive(:request_certificate) do
        later = check(newer)
        { status: 'requested', message: 'Virtual host created', data: { 'status' => 'PENDING' } }
      end
      [described_class.new(domain: reload, strategy: provider).call, later]
    end

    it 'keeps the newer fail through both saves of the older pass', :aggregate_failures do
      older, newer = overlap_with_vhost_request(older: :pass, newer: :fail)

      expect(newer).to have_attributes(persisted: true, vhost_check_skipped: true)
      expect([ownership, older.persisted, reload.parse_vhost['status']]).to eq([not_verified, false, 'PENDING'])
    end

    it 'stores the virtual host without the ownership fields of the older copy' do
      given(ownership_verified: true, verified_by_override: true)
      seen                                                          = nil
      overlap_with_vhost_request(older: :fail, newer: :pass) { seen = [ownership, reload.parse_vhost['status']] }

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

  it 'forgets the lookup time of the earlier owner when an orphaned record is adopted' do
    check(:pass)
    copy = reload.tap(&:reset_verification_for_adoption)

    expect([reload.ownership_lookup_at.nil?, copy.ownership_lookup_at]).to eq([false, nil])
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

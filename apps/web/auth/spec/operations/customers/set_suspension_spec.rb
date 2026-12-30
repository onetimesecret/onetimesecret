# apps/web/auth/spec/operations/customers/set_suspension_spec.rb
#
# frozen_string_literal: true

# Unit tests for Auth::Operations::Customers::SetSuspension.
#
# Covers: successful suspend (+ exactly one audit event + session sweep),
# unsuspend (clears fields, no sweep), idempotent no_change (no save, no
# session sweep, but STILL one audit event since #4337; full mode reruns the
# OAuth grant sweep), the operator reason threaded
# through it (#4338), the colonel privilege guard, and the exact-match session
# predicate (a substring must NOT revoke a different customer's session).
#
# Run: pnpm run test:rspec apps/web/auth/spec/operations/customers/set_suspension_spec.rb

require 'spec_helper'
require 'json'
require 'onetime/models/colonel_audit_event'
require 'auth/operations/customers/set_suspension'

RSpec.describe Auth::Operations::Customers::SetSuspension do
  let(:customer) do
    double(
      'Customer',
      role: 'customer',
      extid: 'ur_test',
      email: 'alice@example.com',
      suspended?: false,
      persist_fields!: true,
      :suspended= => nil,
      :suspended_at= => nil,
      :suspended_by= => nil,
      :suspended_reason= => nil,
    )
  end
  let(:empty_db) { dbclient_with_sessions({}) }

  # Redis-like double for the session sweep. `scan_each` returns an Array
  # (Store.scan_keys calls .first on it), `get` serves plain-JSON payloads.
  def dbclient_with_sessions(sessions)
    db = double('dbclient')
    allow(db).to receive(:scan_each).and_return(sessions.keys)
    allow(db).to receive(:get) { |key| JSON.generate(sessions.fetch(key)) }
    allow(db).to receive(:del)
    db
  end

  before { allow(Onetime::ColonelAuditEvent).to receive(:record) }

  describe 'suspend' do
    it 'stamps the suspension fields, saves, and returns :success' do
      result = described_class.new(
        customer: customer, suspended: true, actor: 'ur_col',
        reason: 'abuse report', dbclient: empty_db,
      ).call

      expect(result.status).to eq(:success)
      expect(result.suspended).to be(true)
      expect(customer).to have_received(:suspended=).with(true)
      expect(customer).to have_received(:suspended_at=).with(kind_of(Integer))
      expect(customer).to have_received(:suspended_by=).with('ur_col')
      expect(customer).to have_received(:suspended_reason=).with('abuse report')
      expect(customer).to have_received(:persist_fields!)
    end

    it 'leaves the grants unchecked flag unset in simple mode' do
      allow(Onetime.auth_config).to receive(:full_enabled?).and_return(false)

      result = described_class.new(customer: customer, suspended: true, actor: 'ur_col', dbclient: empty_db).call

      expect(result.oauth_grants_unchecked).to be_nil
    end

    it 'records exactly one audit event with the reason and revoked count' do
      described_class.new(
        customer: customer, suspended: true, actor: 'ur_col',
        reason: 'abuse report', dbclient: empty_db,
      ).call

      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: 'ur_col',
        verb: 'customer.suspend',
        target: 'ur_test',
        result: :success,
        detail: { reason: 'abuse report', sessions_revoked: 0 },
        # #4333: suspension revokes access and the customer row keeps only the
        # current flag, so the write is fail-closed.
        fail_closed: true,
      )
    end

    context 'with the OAuth provider tables (full mode)' do
      let(:accounts)     { double('accounts dataset') }
      let(:oauth_grants) { double('oauth_grants dataset') }
      let(:auth_db)      { double('auth db', table_exists?: true) }

      before do
        allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)
        stub_const('Auth::Database', double('Auth::Database', connection: auth_db))
        allow(auth_db).to receive(:[]).with(:accounts).and_return(accounts)
        allow(auth_db).to receive(:[]).with(:oauth_grants).and_return(oauth_grants)
      end

      def suspend!
        described_class.new(
          customer: customer, suspended: true, actor: 'ur_col',
          reason: 'abuse report', dbclient: empty_db,
        ).call
      end

      it 'records the revoked grant count in the audit event' do
        allow(accounts).to receive_message_chain(:where, :select_map).and_return([7])
        allow(oauth_grants).to receive(:where).with(account_id: [7], revoked_at: nil)
          .and_return(double(update: 2))

        suspend!

        expect(Onetime::ColonelAuditEvent).to have_received(:record).with(
          hash_including(detail: { reason: 'abuse report', sessions_revoked: 0, oauth_grants_revoked: 2 }),
        )
      end

      it 'returns the revoked grant count in the result', :aggregate_failures do
        allow(accounts).to receive_message_chain(:where, :select_map).and_return([7])
        allow(oauth_grants).to receive(:where).and_return(double(update: 2))

        result = suspend!

        expect(result.oauth_grants_revoked).to eq(2)
        expect(result.oauth_grants_unchecked).to be_nil
      end

      # A 0 with no account checked nothing: right for a customer without
      # one, and also what a process on the wrong auth database sees for
      # every customer. The result says which 0 it is.
      it 'reports that no auth account matched', :aggregate_failures do
        allow(accounts).to receive_message_chain(:where, :select_map).and_return([])
        allow(oauth_grants).to receive(:where)

        result = suspend!

        expect(result.oauth_grants_revoked).to eq(0)
        expect(result.oauth_grants_unchecked).to eq(:no_auth_account)
        expect(oauth_grants).not_to have_received(:where)
      end

      it 'reports a missing auth account on a repeat suspend too' do
        allow(customer).to receive(:suspended?).and_return(true)
        allow(accounts).to receive_message_chain(:where, :select_map).and_return([])

        expect(suspend!.oauth_grants_unchecked).to eq(:no_auth_account)
      end

      # The repair for an account suspended before the sweep existed.
      it 'sweeps the grants again when the account is already suspended', :aggregate_failures do
        allow(customer).to receive(:suspended?).and_return(true)
        allow(accounts).to receive_message_chain(:where, :select_map).and_return([7])
        allow(oauth_grants).to receive(:where).with(account_id: [7], revoked_at: nil)
          .and_return(double(update: 1))

        result = suspend!

        expect(result.status).to eq(:no_change)
        expect(result.oauth_grants_revoked).to eq(1)
        expect(customer).not_to have_received(:persist_fields!)
        # A revocation is an applied effect: fail-closed, not a no_change row.
        expect(Onetime::ColonelAuditEvent).to have_received(:record).with(
          hash_including(
            verb: 'customer.suspend',
            detail: { reason: 'abuse report', already_suspended: true, sessions_revoked: 0, oauth_grants_revoked: 1 },
            fail_closed: true,
          ),
        )
      end

      it 'records a repeat suspend that revoked nothing as a no_change attempt' do
        allow(customer).to receive(:suspended?).and_return(true)
        allow(accounts).to receive_message_chain(:where, :select_map).and_return([7])
        allow(oauth_grants).to receive(:where).and_return(double(update: 0))

        suspend!

        expect(Onetime::ColonelAuditEvent).to have_received(:record).with(
          hash_including(detail: { outcome: 'no_change', suspended: true, reason: 'abuse report' }),
        )
      end

      # Migration 013 creates oauth_grants unconditionally, so a full-mode
      # database without it is another one, or unmigrated: a bin/ots shell
      # with the wrong AUTH_DATABASE_URL, which never runs the migrations.
      it 'reports a database without the oauth_grants table as not checked', :aggregate_failures do
        allow(auth_db).to receive(:table_exists?).with(:oauth_grants).and_return(false)
        allow(accounts).to receive(:where)

        result = suspend!

        expect(result.oauth_grants_revoked).to be_nil
        expect(result.oauth_grants_unchecked).to eq(:no_grants_table)
        expect(accounts).not_to have_received(:where)
        # The audit detail and the colonel response stay as they were for nil.
        expect(Onetime::ColonelAuditEvent).to have_received(:record).with(
          hash_including(detail: { reason: 'abuse report', sessions_revoked: 0 }),
        )
      end

      it 'never sweeps the grants on unsuspend' do
        allow(customer).to receive(:suspended?).and_return(true)
        allow(accounts).to receive(:where)

        described_class.new(customer: customer, suspended: false, actor: 'ur_col', dbclient: empty_db).call

        expect(accounts).not_to have_received(:where)
      end

      it 'matches no account when the customer has neither extid nor email', :aggregate_failures do
        allow(customer).to receive_messages(extid: '', email: '')
        allow(accounts).to receive(:where)

        expect(suspend!.oauth_grants_revoked).to eq(0)
        expect(accounts).not_to have_received(:where)
      end

      # The suspension is saved before the sweep, so a failed revocation is
      # recorded rather than raised as a failed suspend.
      it 'records a failed revocation in the audit event and still suspends', :aggregate_failures do
        allow(accounts).to receive(:where).and_raise(RuntimeError, 'auth db down')

        result = suspend!

        expect(result.status).to eq(:success)
        expect(Onetime::ColonelAuditEvent).to have_received(:record).with(
          hash_including(detail: { reason: 'abuse report', sessions_revoked: 0, oauth_grants_revoked: 'failed' }),
        )
      end
    end

    it 'revokes only sessions whose identity EXACTLY matches the customer' do
      db = dbclient_with_sessions(
        'session:aaa' => { 'email' => 'alice@example.com', 'authenticated' => true },
        'session:bbb' => { 'external_id' => 'ur_test' },
        # Substring trap: a *different* customer whose email contains the
        # target's email must NOT be revoked.
        'session:ccc' => { 'email' => 'not-alice@example.com' },
        'session:ddd' => { 'email' => 'someone@else.com' },
      )

      result = described_class.new(
        customer: customer, suspended: true, actor: 'ur_col', dbclient: db,
      ).call

      expect(db).to have_received(:del).with('session:aaa')
      expect(db).to have_received(:del).with('session:bbb')
      expect(db).not_to have_received(:del).with('session:ccc')
      expect(db).not_to have_received(:del).with('session:ddd')
      expect(result.sessions_revoked).to eq(2)
    end

    # #4337: idempotent in EFFECT, not in the trail. Nothing is saved and no
    # session is swept, but an operator deliberately reached for the suspend
    # button on a named account — that ATTEMPT is what a reviewer needs, and
    # the outcome being "already there" does not make it uninteresting.
    it 'is a no_change (no save, no session sweep) but still records the attempt when already suspended' do
      allow(customer).to receive(:suspended?).and_return(true)
      db = dbclient_with_sessions('session:aaa' => { 'email' => 'alice@example.com' })

      result = described_class.new(
        customer: customer, suspended: true, actor: 'ur_col', dbclient: db,
      ).call

      expect(result.status).to eq(:no_change)
      expect(customer).not_to have_received(:persist_fields!)
      expect(db).not_to have_received(:del)
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: 'ur_col',
        verb: 'customer.suspend',
        target: 'ur_test',
        result: :success,
        detail: { outcome: 'no_change', suspended: true },
      )
    end

    # Nothing was revoked or destroyed, so the no-change write stays fail-open
    # — the one place it differs from the applied suspend above.
    it 'does not fail closed on a no_change, unlike the applied suspend' do
      allow(customer).to receive(:suspended?).and_return(true)

      described_class.new(
        customer: customer, suspended: true, actor: 'ur_col', dbclient: empty_db,
      ).call

      expect(Onetime::ColonelAuditEvent).to have_received(:record).with(hash_excluding(:fail_closed))
    end

    # #4338: the operator reason threads through the no-change path too.
    it 'carries an operator reason into the no_change detail' do
      allow(customer).to receive(:suspended?).and_return(true)

      described_class.new(
        customer: customer, suspended: true, actor: 'ur_col', dbclient: empty_db,
        reason: 'ticket OPS-42',
      ).call

      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        hash_including(detail: { outcome: 'no_change', suspended: true, reason: 'ticket OPS-42' }),
      )
    end

    it 'refuses to suspend a colonel-role account (no save)' do
      allow(customer).to receive(:role).and_return('colonel')

      expect do
        described_class.new(
          customer: customer, suspended: true, actor: 'ur_col', dbclient: empty_db,
        ).call
      end.to raise_error(described_class::PrivilegedAccount)

      expect(customer).not_to have_received(:persist_fields!)
    end

    # The Onetime::AuditedFailure mechanism. The PrivilegedAccount guard raises
    # BEFORE the success-path record call, so this is the only thing that proves
    # a raising op still lands in the audit trail. Message expectation (not a
    # store read): ColonelAuditEvent.record swallows its own errors and returns
    # nil, so a store read here could pass or fail for unrelated reasons.
    it 'records exactly one result: :failure event on the privilege guard and re-raises' do
      allow(customer).to receive(:role).and_return('colonel')

      expect do
        described_class.new(
          customer: customer, suspended: true, actor: 'ur_col', dbclient: empty_db,
        ).call
      end.to raise_error(described_class::PrivilegedAccount, /Colonel accounts cannot be suspended/)

      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        hash_including(
          actor: 'ur_col',
          verb: 'customer.suspend',
          target: customer.extid,
          result: :failure,
          detail: hash_including(
            error: 'Auth::Operations::Customers::SetSuspension::PrivilegedAccount',
          ),
        ),
      )
    end

    it 'treats a blank reason as nil in fields and audit detail' do
      described_class.new(
        customer: customer, suspended: true, actor: 'ur_col',
        reason: '   ', dbclient: empty_db,
      ).call

      expect(customer).to have_received(:suspended_reason=).with(nil)
      expect(Onetime::ColonelAuditEvent).to have_received(:record).with(
        hash_including(detail: { reason: nil, sessions_revoked: 0 }),
      )
    end
  end

  describe 'unsuspend' do
    before { allow(customer).to receive(:suspended?).and_return(true) }

    it 'clears all suspension fields, saves, and audits customer.unsuspend' do
      db = dbclient_with_sessions('session:aaa' => { 'email' => 'alice@example.com' })

      result = described_class.new(
        customer: customer, suspended: false, actor: 'ur_col', dbclient: db,
      ).call

      expect(result.status).to eq(:success)
      expect(customer).to have_received(:suspended=).with(false)
      expect(customer).to have_received(:suspended_at=).with(nil)
      expect(customer).to have_received(:suspended_by=).with(nil)
      expect(customer).to have_received(:suspended_reason=).with(nil)
      expect(customer).to have_received(:persist_fields!)
      # Unsuspending never sweeps sessions (there is nothing to revoke).
      expect(db).not_to have_received(:del)
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: 'ur_col',
        verb: 'customer.unsuspend',
        target: 'ur_test',
        result: :success,
        detail: { sessions_revoked: 0 },
        fail_closed: true,
      )
    end

    it 'allows unsuspending a colonel-role account (guard is suspend-only)' do
      allow(customer).to receive(:role).and_return('colonel')

      result = described_class.new(
        customer: customer, suspended: false, actor: 'ur_col', dbclient: empty_db,
      ).call

      expect(result.status).to eq(:success)
    end

    # The verb still follows the DIRECTION asked for, so a filter on
    # `customer.unsuspend` finds the releases that were attempted too — not
    # just the ones that moved.
    it 'is a no_change when not suspended, recorded under the unsuspend verb' do
      allow(customer).to receive(:suspended?).and_return(false)

      result = described_class.new(
        customer: customer, suspended: false, actor: 'ur_col', dbclient: empty_db,
      ).call

      expect(result.status).to eq(:no_change)
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: 'ur_col',
        verb: 'customer.unsuspend',
        target: 'ur_test',
        result: :success,
        detail: { outcome: 'no_change', suspended: false },
      )
    end
  end
end

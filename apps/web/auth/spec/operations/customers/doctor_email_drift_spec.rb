# apps/web/auth/spec/operations/customers/doctor_email_drift_spec.rb
#
# frozen_string_literal: true

# Unit tests for the three email-drift checks added to
# Auth::Operations::Customers::Doctor by #3731 PR-C1, plus the case-only
# sibling :auth_email_not_canonical (#4726):
#
#   :auth_email_drift       — one of the Redis-vs-SQL comparisons in the
#                             doctor. Without it a ChangeEmail run that returned
#                             :partial is undetectable, because every other
#                             check compares Redis against Redis.
#   :auth_email_not_canonical — the two stores match only case-insensitively;
#                             report-only, naming the store that holds the
#                             non-canonical bytes (accounts row -> `bin/ots
#                             customers normalize-emails`; Customer record
#                             under a canonical row -> `customers change-email`).
#   :org_email_index_stale  — the org-scoped index Familia never auto-populates.
#   :org_contact_email_stale — default workspaces contacting a dead address.
#
# The checks are private and are exercised directly rather than through #call,
# so that a failure here names the check that broke instead of dragging in the
# seven unrelated per-customer checks (and the customer double they'd need).
#
# Run: bundle exec rspec apps/web/auth/spec/operations/customers/doctor_email_drift_spec.rb

require 'spec_helper'
require 'auth/database'
require 'auth/operations/customers/doctor'

RSpec.describe Auth::Operations::Customers::Doctor do
  let(:email) { 'live@example.com' }
  let(:issues)   { [] }
  let(:repaired) { [] }

  let(:customer) do
    double(
      'Customer',
      email: email,
      objid: 'obj_c',
      extid: 'ur_c',
      obscure_email: 'li***@e***.com',
      organization_instances: [],
      provisioning_failed?: false,
      closing?: false,
    )
  end

  before do
    allow(OT).to receive(:info)
    allow(OT).to receive(:le)
    # On a real schema in integration/full/address_change_ends_mailed_links_spec.rb.
    allow(Auth::Operations::RetireMailedKeys).to receive(:call)
  end

  def doctor(repair: false)
    described_class.new(customer: customer, repair: repair, actor: 'cli')
  end

  # =========================================================================
  describe ':auth_email_drift' do
    let(:by_external_id) { double('by_external_id') }
    let(:by_id)          { double('by_id', update: 1) }
    let(:accounts)       { double('accounts') }
    let(:db)             { double('db') }

    before do
      allow(Auth::Database).to receive(:connection).and_return(db)
      allow(db).to receive(:[]).with(:accounts).and_return(accounts)
      allow(db).to receive(:transaction) { |&blk| blk.call }
      allow(accounts).to receive(:where).with(external_id: 'ur_c').and_return(by_external_id)
      allow(accounts).to receive(:where).with(id: 42).and_return(by_id)
      # The doctor reads the accounts row ONCE (memoized `auth_account`) and
      # shares it with :sso_customer_unverified, hence :status_id in the select.
      allow(by_external_id).to receive(:select).with(*described_class::AUTH_ACCOUNT_COLUMNS).and_return(by_external_id)
    end

    def run(repair: false)
      doctor(repair: repair).send(:check_auth_email_drift, issues, repaired)
    end

    it 'reports nothing when the accounts row agrees with the Customer' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: email })

      run

      expect(issues).to be_empty
    end

    it 'ignores case, matching the citext column' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'LIVE@Example.com' })

      run

      expect(issues).to be_empty
    end

    it 'reports a critical, repairable issue when the two stores disagree' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'stale@example.com' })

      run

      expect(issues.size).to eq(1)
      expect(issues.first[:check]).to eq(:auth_email_drift)
      expect(issues.first[:severity]).to eq(:critical)
      expect(issues.first[:repairable]).to be true
    end

    it 'obscures both addresses in the reported message' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'stale@example.com' })

      run

      expect(issues.first[:message]).not_to include('stale@example.com')
      expect(issues.first[:message]).not_to include(email)
    end

    it 'repairs Redis -> SQL only: the Customer address is written into accounts' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'stale@example.com' })

      run(repair: true)

      expect(by_id).to have_received(:update).with(hash_including(email: email))
      expect(repaired).to eq([{ customer: 'ur_c', action: :auth_email_drift_repaired }])
    end

    it 'does not write anything on an audit-only run' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'stale@example.com' })

      run

      expect(by_id).not_to have_received(:update)
      expect(repaired).to be_empty
    end

    # Migration 015 (ADR-051): the verification columns qualify the row's
    # address, so proof recorded for the SQL address does not carry over to
    # the Customer's.
    context 'with the migration 015 verification columns' do
      let(:row) do
        {
          id: 42, email: 'stale@example.com', status_id: 2, login: 'obj_c',
          email_verified_at: Time.utc(2026, 1, 2), email_verified_by: 'email', email_verification_hold: nil
        }
      end

      before do
        allow(by_external_id).to receive(:first).and_return(row)
        allow(customer).to receive_messages(mailbox_verified?: true, verified_by: 'email')
      end

      it 'clears them when the repair moves the row to another mailbox' do
        run(repair: true)

        expect(by_id).to have_received(:update).with(
          hash_including(email: email, email_verified_at: nil, email_verified_by: nil, email_verification_hold: nil),
        )
      end

      it 'leaves them alone when the two addresses name one mailbox' do
        row[:email] = " #{email}"

        run(repair: true)

        expect(by_id).to have_received(:update) do |attrs|
          expect(attrs.keys).to contain_exactly(:email, :updated_at)
        end
      end

      # The later checks read the shared memo; they must judge the repaired
      # row, not the address the repair replaced.
      it 'lets :auth_email_verification_drift judge the repaired row on the same run' do
        instance = doctor(repair: true)

        instance.send(:check_auth_email_drift, issues, repaired)
        instance.send(:check_auth_login_link, issues)

        expect(by_external_id).to have_received(:first).once
        expect(issues.map { |i| i[:check] }).to eq([:auth_email_drift, :auth_email_verification_drift])
      end
    end

    # A missing row is a provisioning gap owned by `customers sync-auth-accounts`,
    # not drift.
    it 'stays silent when there is no accounts row at all' do
      allow(by_external_id).to receive(:first).and_return(nil)

      run

      expect(issues).to be_empty
    end

    it 'is skipped entirely in simple mode (no auth database)' do
      allow(Auth::Database).to receive(:connection).and_return(nil)

      run

      expect(issues).to be_empty
    end

    # Reported rather than read as "no row" (doctor_auth_account_unreadable_spec.rb).
    it 'never aborts the sweep when the auth database is unreachable, and says it did not check' do
      allow(by_external_id).to receive(:first).and_raise(StandardError, 'db down')

      expect { run }.not_to raise_error
      expect(issues.map { |issue| issue[:check] }).to eq([:auth_account_unreadable])
      expect(issues.first[:checks_not_run]).to eq([:auth_email_drift])
    end
  end

  # =========================================================================
  # The case-only sibling of :auth_email_drift (#4726). The drift check ignores
  # case on purpose, so a row the identity provider's casing left behind
  # passes it. The SQL-side examples list exactly the rows
  # `bin/ots customers normalize-emails` would; the hash-side examples cover
  # the residue that command cannot see (SQL canonical, Customer hash not).
  describe ':auth_email_not_canonical' do
    let(:by_external_id) { double('by_external_id') }
    let(:by_id)          { double('by_id', update: 1) }
    let(:accounts)       { double('accounts') }
    let(:db)             { double('db') }

    before do
      allow(Auth::Database).to receive(:connection).and_return(db)
      allow(db).to receive(:[]).with(:accounts).and_return(accounts)
      allow(db).to receive(:transaction) { |&blk| blk.call }
      allow(accounts).to receive(:where).with(external_id: 'ur_c').and_return(by_external_id)
      allow(accounts).to receive(:where).with(id: 42).and_return(by_id)
      allow(by_external_id).to receive(:select).with(*described_class::AUTH_ACCOUNT_COLUMNS).and_return(by_external_id)
    end

    def run(repair: false)
      doctor(repair: repair).send(:check_auth_email_canonical, issues)
    end

    it 'reports nothing when the accounts row is already canonical' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: email })

      run

      expect(issues).to be_empty
    end

    it 'reports a high, non-repairable issue for a row that differs from the Customer only by case' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'LIVE@Example.com' })

      run

      expect(issues.size).to eq(1)
      expect(issues.first).to include(
        check: :auth_email_not_canonical,
        severity: :high,
        repairable: false,
      )
      expect(issues.first[:repair_action]).to include('normalize-emails')
    end

    it 'obscures the address in the reported message' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'LIVE@Example.com' })

      run

      expect(issues.first[:message]).not_to include('LIVE@Example.com')
      expect(issues.first[:message]).not_to include(email)
    end

    # Same rows the normalize-emails scan finds: canonical_email is NFC +
    # downcase, so a pre-normalization Customer that carries the raw bytes
    # itself is still reported.
    it 'reports a row whose Customer holds the same mixed-case bytes' do
      allow(customer).to receive(:email).and_return('LIVE@Example.com')
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'LIVE@Example.com' })

      run

      expect(issues.size).to eq(1)
      expect(issues.first[:check]).to eq(:auth_email_not_canonical)
    end

    it 'names the accounts row as the store holding the non-canonical bytes' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'LIVE@Example.com' })

      run

      expect(issues.first[:message]).to include('the auth accounts row')
      expect(issues.first[:message]).not_to include('the Customer record')
      expect(issues.first[:non_canonical_in]).to eq(['the auth accounts row'])
    end

    it 'never writes to the accounts row, even on a repair run' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'LIVE@Example.com' })

      run(repair: true)

      expect(by_id).not_to have_received(:update)
      expect(issues.first[:repairable]).to be false
    end

    # The residue of a normalize-emails row that ended :partial: the SQL write
    # landed, the Customer hash did not. normalize-emails selects by the SQL
    # bytes and never revisits it; the drift check ignores case; so this is
    # the only check that can see it.
    context 'when the accounts row is canonical but the Customer record is not' do
      before do
        allow(customer).to receive(:email).and_return('LIVE@Example.com')
        allow(by_external_id).to receive(:first).and_return({ id: 42, email: email })
      end

      it 'reports the same high, non-repairable check naming the Customer record' do
        run

        expect(issues.size).to eq(1)
        expect(issues.first).to include(
          check: :auth_email_not_canonical,
          severity: :high,
          repairable: false,
          non_canonical_in: ['the Customer record'],
        )
        expect(issues.first[:message]).to include('the Customer record')
        expect(issues.first[:message]).not_to include('the auth accounts row')
      end

      it 'points at change-email, not normalize-emails, which would not select the row' do
        run

        expect(issues.first[:repair_action]).to include('bin/ots customers change-email ur_c')
        expect(issues.first[:repair_action]).to include('<lowercase address> --apply')
        expect(issues.first[:repair_action]).not_to start_with('Run `bin/ots customers normalize-emails')
      end

      it 'obscures the address in the message and the repair hint' do
        run

        expect(issues.first[:message]).not_to include('LIVE@Example.com')
        expect(issues.first[:message]).not_to include(email)
        expect(issues.first[:repair_action]).not_to include(email)
      end

      it 'never writes anything, even on a repair run' do
        run(repair: true)

        expect(by_id).not_to have_received(:update)
        expect(repaired).to be_empty
      end

      it 'is invisible to :auth_email_drift, which compares case-insensitively' do
        doctor.send(:check_auth_email_drift, issues, repaired)

        expect(issues).to be_empty
      end
    end

    it 'names both stores when neither holds canonical bytes, and still points at normalize-emails' do
      allow(customer).to receive(:email).and_return('LIVE@Example.com')
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'LIVE@Example.com' })

      run

      expect(issues.size).to eq(1)
      expect(issues.first[:non_canonical_in]).to eq(['the auth accounts row', 'the Customer record'])
      expect(issues.first[:message]).to include('the auth accounts row and the Customer record')
      expect(issues.first[:repair_action]).to include('normalize-emails')
    end

    # A different address is :auth_email_drift territory; reporting it twice
    # would double-count one row, and the drift repair settles both.
    it 'stays silent when the two stores name different addresses' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'Stale@example.com' })

      run

      expect(issues).to be_empty
    end

    it 'stays silent when there is no accounts row at all' do
      allow(by_external_id).to receive(:first).and_return(nil)

      run

      expect(issues).to be_empty
    end

    it 'is skipped entirely in simple mode (no auth database)' do
      allow(Auth::Database).to receive(:connection).and_return(nil)

      run

      expect(issues).to be_empty
    end

    # Reported rather than read as "no row" (doctor_auth_account_unreadable_spec.rb).
    it 'never aborts the sweep when the auth database is unreachable, and says it did not check' do
      allow(by_external_id).to receive(:first).and_raise(StandardError, 'db down')

      expect { run }.not_to raise_error
      expect(issues.map { |issue| issue[:check] }).to eq([:auth_account_unreadable])
      expect(issues.first[:checks_not_run]).to eq([:auth_email_not_canonical])
    end

    it 'shares the one memoized accounts read with :auth_email_drift' do
      allow(by_external_id).to receive(:first).and_return({ id: 42, email: 'LIVE@Example.com' })
      instance = doctor

      instance.send(:check_auth_email_drift, issues, repaired)
      instance.send(:check_auth_email_canonical, issues)

      expect(by_external_id).to have_received(:first).once
      expect(issues.map { |i| i[:check] }).to eq([:auth_email_not_canonical])
    end
  end

  # =========================================================================
  describe ':org_email_index_stale' do
    let(:org_index) { double('org.email_index') }
    let(:org)       { double('Organization', extid: 'og_a', email_index: org_index) }

    before do
      allow(Auth::Database).to receive(:connection).and_return(nil)
      allow(customer).to receive(:organization_instances).and_return([org])
    end

    def run(repair: false)
      doctor(repair: repair).send(:check_org_email_index, issues, repaired)
    end

    it 'reports nothing when the org index is correct and has no stale keys' do
      allow(org_index).to receive(:get).with(email).and_return('obj_c')
      allow(org_index).to receive(:hgetall).and_return({ email => 'obj_c' })

      run

      expect(issues).to be_empty
    end

    # The post-email-change signature: old key still points here, new key absent.
    it 'reports and repairs a missing entry alongside a stale one' do
      allow(org_index).to receive(:get).with(email).and_return(nil)
      allow(org_index).to receive(:hgetall).and_return({ 'old@example.com' => 'obj_c' })
      allow(org_index).to receive(:[]=)
      allow(org_index).to receive(:remove_field)

      run(repair: true)

      expect(issues.first[:check]).to eq(:org_email_index_stale)
      expect(issues.first[:repairable]).to be true
      expect(org_index).to have_received(:[]=).with(email, 'obj_c')
      expect(org_index).to have_received(:remove_field).with('old@example.com')
      expect(repaired.first).to include(action: :org_email_index_rekeyed, org: 'og_a', stale_keys: 1)
    end

    it 'reports a stale key even when the correct entry already exists' do
      allow(org_index).to receive(:get).with(email).and_return('obj_c')
      allow(org_index).to receive(:hgetall).and_return({ email => 'obj_c', 'old@example.com' => 'obj_c' })

      run

      expect(issues.size).to eq(1)
      expect(issues.first[:stale_keys]).to eq(1)
    end

    # Overwriting would STEAL the other customer's entry.
    it 'refuses to repair an entry held by a different customer' do
      allow(org_index).to receive(:get).with(email).and_return('obj_other')
      allow(org_index).to receive(:hgetall).and_return({})
      allow(org_index).to receive(:[]=)

      run(repair: true)

      expect(issues.first[:repairable]).to be false
      expect(org_index).not_to have_received(:[]=)
      expect(repaired).to be_empty
    end

    it 'does not write anything on an audit-only run' do
      allow(org_index).to receive(:get).with(email).and_return(nil)
      allow(org_index).to receive(:hgetall).and_return({ 'old@example.com' => 'obj_c' })
      allow(org_index).to receive(:[]=)
      allow(org_index).to receive(:remove_field)

      run

      expect(org_index).not_to have_received(:[]=)
      expect(org_index).not_to have_received(:remove_field)
    end
  end

  # =========================================================================
  describe ':org_contact_email_stale' do
    let(:stale_contact) { 'old@example.com' }
    let(:customer_email_index)  { double('Customer.email_index', get: nil) }
    let(:org_contact_email_index) { double('Organization.contact_email_index', get: nil) }

    let(:org) do
      instance = double(
        'Organization',
        extid: 'og_d',
        identifier: 'og_d',
        is_default: 'true',
        contact_email: stale_contact,
      )
      allow(instance).to receive(:owner?).with(customer).and_return(true)
      allow(instance).to receive(:contact_email=)
      allow(instance).to receive(:update_in_class_contact_email_index)
      allow(instance).to receive(:persist_fields!)
      instance
    end

    before do
      allow(Auth::Database).to receive(:connection).and_return(nil)
      allow(customer).to receive(:organization_instances).and_return([org])
      allow(Onetime::Customer).to receive(:email_index).and_return(customer_email_index)
      allow(Onetime::Organization).to receive(:contact_email_index).and_return(org_contact_email_index)
    end

    def run(repair: false)
      doctor(repair: repair).send(:check_org_contact_email, issues, repaired)
    end

    it 'reports a default workspace whose contact address belongs to no account' do
      run

      expect(issues.size).to eq(1)
      expect(issues.first[:check]).to eq(:org_contact_email_stale)
      expect(issues.first[:severity]).to eq(:warning)
      expect(issues.first[:repairable]).to be true
    end

    it 'repairs by pointing contact_email at the customer address and re-keying the index' do
      run(repair: true)

      expect(org).to have_received(:contact_email=).with(email)
      expect(org).to have_received(:update_in_class_contact_email_index).with(stale_contact)
      expect(org).to have_received(:persist_fields!).with(:contact_email)
      expect(repaired.first).to include(action: :org_contact_email_updated, org: 'og_d')
    end

    it 'leaves a contact deliberately set to another live account alone' do
      allow(customer_email_index).to receive(:get).with(stale_contact).and_return('obj_colleague')

      run

      expect(issues).to be_empty
    end

    it 'never touches a SHARED (non-default) organization' do
      allow(org).to receive(:is_default).and_return('false')

      run

      expect(issues).to be_empty
      expect(org).not_to have_received(:contact_email=)
    end

    it 'never touches an org the customer does not own' do
      allow(org).to receive(:owner?).with(customer).and_return(false)

      run

      expect(issues).to be_empty
    end

    it 'reports but refuses to repair when another org already holds the customer address' do
      allow(org_contact_email_index).to receive(:get).with(email).and_return('og_other')

      run(repair: true)

      expect(issues.first[:repairable]).to be false
      expect(org).not_to have_received(:contact_email=)
      expect(repaired).to be_empty
    end

    it 'does not write anything on an audit-only run' do
      run

      expect(org).not_to have_received(:contact_email=)
      expect(org).not_to have_received(:persist_fields!)
    end
  end

  # =========================================================================
  # Failure auditing. The doctor deliberately does NOT use the audit_failures
  # macro: the macro records unconditionally, and this op's DEFAULT mode is a
  # pure diagnostic read that must never write an audit event (CONTRACT 4).
  # The gate is the same one the success event uses — a repair run with a
  # known actor — so these two tests are the contract.
  describe 'failure auditing (gated on the repair path)' do
    before do
      allow(Onetime::ColonelAuditEvent).to receive(:record)
      # Blow up in the first data check (the closure-marker check before it
      # only reads closing?) so the raise is deterministic regardless of
      # which checks the customer double happens to satisfy.
      allow(customer).to receive(:default_org_id).and_raise(Onetime::Problem, 'redis down')
    end

    it 'records ONE result: :failure event on a --repair run, and re-raises' do
      expect { doctor(repair: true).call }.to raise_error(Onetime::Problem, /redis down/)

      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        hash_including(
          actor: 'cli',
          verb: 'customer.doctor_repair',
          target: 'ur_c',
          result: :failure,
          detail: hash_including(error: 'Onetime::Problem', message: 'redis down'),
        ),
      )
    end

    # A `--all` sweep runs this op per customer. If a diagnostic failure wrote
    # an event, one broken datastore would emit up to MAX_EVENTS of them and
    # evict the real destructive-action trail from the count-capped set.
    it 'records NOTHING on a diagnostic run, even though it raises the same way' do
      expect { doctor(repair: false).call }.to raise_error(Onetime::Problem, /redis down/)

      expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
    end
  end
end

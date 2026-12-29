# spec/unit/onetime/operations/memberships/set_role_spec.rb
#
# frozen_string_literal: true

# Unit tests for Onetime::Operations::Memberships::SetRole (#3731).
#
# Two layers:
#   1. Mocked contract — status routing, exactly-one-audit, no-op audits
#      nothing, invalid-role / not-found / last-owner guardrail, dry run.
#      No datastore.
#   2. Real materialization — a member -> owner change flips
#      can?('manage_org') from false to true, proving the op re-materializes
#      entitlements via change_role! (the whole point of the issue).
#
# Run: pnpm run test:rspec spec/unit/onetime/operations/memberships/set_role_spec.rb

require 'spec_helper'
require 'onetime/models/colonel_audit_event'
require 'onetime/operations/memberships/set_role'

RSpec.describe Onetime::Operations::Memberships::SetRole do
  let(:actor) { 'ur_col_public_extid' } # PUBLIC identity (extid/email)

  let(:org) do
    double('Organization', objid: 'org-obj-1', extid: 'on_org_ext')
  end

  let(:customer) do
    double('Customer', objid: 'cust-obj-1', extid: 'ur_member')
  end

  before { allow(Onetime::ColonelAuditEvent).to receive(:record) }

  describe 'mocked contract' do
    let(:membership) do
      double(
        'OrganizationMembership',
        role: 'member',
        active?: true,
        owner?: false,
      )
    end

    before do
      allow(Onetime::OrganizationMembership)
        .to receive(:find_by_org_customer).with('org-obj-1', 'cust-obj-1').and_return(membership)
      allow(membership).to receive(:change_role!).and_return(true)
    end

    [true, false].each do |dry_run|
      it "refuses to promote an anonymous member (dry_run=#{dry_run})" do
        allow(customer).to receive(:anonymous?).and_return(true)

        result = described_class.new(
          org: org, customer: customer, new_role: 'owner', actor: actor, dry_run: dry_run
        ).call

        expect(result.status).to eq(:anonymous_owner)
        expect(membership).not_to have_received(:change_role!)
        expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
          hash_including(verb: 'membership.set_role', result: :failure, detail: hash_including(reason: 'anonymous_owner')),
        )
      end
    end

    it 'changes the role and returns :success with from/to' do
      result = described_class.new(org: org, customer: customer, new_role: 'admin', actor: actor).call

      expect(result.status).to eq(:success)
      expect(result.from).to eq('member')
      expect(result.to).to eq('admin')
      expect(result.org_id).to eq('on_org_ext')
      expect(result.customer_id).to eq('ur_member')
      expect(membership).to have_received(:change_role!).with('admin')
    end

    describe 'when another request changed the membership after the lookup' do
      def call_op = described_class.new(org: org, customer: customer, new_role: 'admin', actor: actor).call

      it 'answers :not_found and records one refusal when the member was removed' do
        allow(membership).to receive(:change_role!).and_raise(Onetime::RecordNotFound, 'gone')
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer).and_return(membership, nil)

        expect(call_op.status).to eq(:not_found)
        expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(hash_including(result: :failure))
      end

      it 'checks the new role again: the last owner is not demoted' do
        owner = double('OrganizationMembership', role: 'owner', active?: true, owner?: true)
        allow(membership).to receive(:change_role!).and_raise(Onetime::OrganizationMembership::RoleChanged, 'changed')
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer).and_return(membership, owner)
        allow(Onetime::OrganizationMembership).to receive(:active_for_org).with(org).and_return([owner])

        expect(call_op.status).to eq(:last_owner)
      end

      it 'gives up when the role keeps changing' do
        allow(membership).to receive(:change_role!).and_raise(Onetime::OrganizationMembership::RoleChanged, 'changed')

        expect { call_op }.to raise_error(Onetime::OrganizationMembership::RoleChanged)
        expect(membership).to have_received(:change_role!).exactly(3).times
      end
    end

    it 'records EXACTLY ONE audit event (public actor, target = member extid, org_id in detail)' do
      described_class.new(org: org, customer: customer, new_role: 'admin', actor: actor).call

      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: actor,
        verb: 'membership.set_role',
        target: 'ur_member',
        result: :success,
        detail: { from: 'member', to: 'admin', org_id: 'on_org_ext' },
        # #4333: a role change is only evidenced by the trail, so the write is
        # fail-closed — an unwritable event raises instead of reporting success.
        fail_closed: true,
      )
    end

    # #4337: a no-change mutates nothing but is still a deliberate reach for a
    # privileged role, so it records under the SAME verb, marked
    # `outcome: 'no_change'` — and NOT fail-closed, since nothing moved.
    it 'is a :no_change (no change_role!) but still audits the attempt when already at the target role' do
      allow(membership).to receive(:role).and_return('admin')

      result = described_class.new(org: org, customer: customer, new_role: 'admin', actor: actor).call

      expect(result.status).to eq(:no_change)
      expect(membership).not_to have_received(:change_role!)
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: actor,
        verb: 'membership.set_role',
        target: 'ur_member',
        result: :success,
        detail: { outcome: 'no_change', from: 'admin', to: 'admin', org_id: 'on_org_ext' },
      )
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record).with(
        hash_including(fail_closed: true),
      )
    end

    # A refusal is an ATTEMPTED privileged mutation, so it lands in the trail
    # with the same verb/target as a success — differing only in result:/detail.
    it 'returns :invalid_role (no lookup) and records ONE result: :failure event' do
      result = described_class.new(org: org, customer: customer, new_role: 'wizard', actor: actor).call

      expect(result.status).to eq(:invalid_role)
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: actor,
        verb: 'membership.set_role',
        target: 'ur_member',
        result: :failure,
        detail: { reason: 'invalid_role', from: nil, to: 'wizard', org_id: 'on_org_ext' },
      )
    end

    it 'returns :not_found and records ONE result: :failure event' do
      allow(Onetime::OrganizationMembership)
        .to receive(:find_by_org_customer).with('org-obj-1', 'cust-obj-1').and_return(nil)

      result = described_class.new(org: org, customer: customer, new_role: 'admin', actor: actor).call

      expect(result.status).to eq(:not_found)
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: actor,
        verb: 'membership.set_role',
        target: 'ur_member',
        result: :failure,
        detail: { reason: 'not_found', from: nil, to: 'admin', org_id: 'on_org_ext' },
      )
    end

    # The Onetime::AuditedFailure mechanism. change_role! re-materializes
    # entitlements and runs BEFORE the success-path record call, so a raise
    # there leaves a half-changed membership with no trail unless the macro
    # fires. Message expectation, not a store read: ColonelAuditEvent.record
    # swallows its own errors.
    it 'records ONE result: :failure event when change_role! raises, and re-raises' do
      allow(membership).to receive(:change_role!).and_raise(Onetime::Problem, 'materialize failed')

      expect do
        described_class.new(org: org, customer: customer, new_role: 'admin', actor: actor).call
      end.to raise_error(Onetime::Problem, /materialize failed/)

      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        hash_including(
          actor: actor,
          verb: 'membership.set_role',
          target: 'ur_member', # literal: a broken target lambda silently lands as 'unknown'
          result: :failure,
          detail: hash_including(error: 'Onetime::Problem', message: 'materialize failed'),
        ),
      )
    end
  end

  describe 'with dry_run: true' do
    let(:membership) do
      double('OrganizationMembership', role: 'member', active?: true, owner?: false)
    end

    def dry_run(new_role: 'admin', **)
      described_class.new(org: org, customer: customer, new_role: new_role, actor: actor, dry_run: true, **).call
    end

    before do
      allow(Onetime::ColonelAuditEvent).to receive(:record_access)
      allow(Onetime::OrganizationMembership)
        .to receive(:find_by_org_customer).with('org-obj-1', 'cust-obj-1').and_return(membership)
      allow(membership).to receive(:change_role!)
    end

    it 'returns :dry_run with from/to and changes nothing' do
      result = dry_run

      expect(result.status).to eq(:dry_run)
      expect([result.from, result.to]).to eq(%w[member admin])
      expect(membership).not_to have_received(:change_role!)
    end

    it 'records ONE preview on the observation trail, never the operator trail (#4337)' do
      dry_run(reason: 'promoted')

      expect(Onetime::ColonelAuditEvent).to have_received(:record_access).once.with(
        actor: actor,
        verb: 'membership.set_role',
        target: 'ur_member',
        result: 'preview',
        detail: { from: 'member', to: 'admin', org_id: 'on_org_ext', reason: 'promoted', dry_run: true },
      )
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
    end

    it 'previews a :no_change with the outcome marker instead of an attempt' do
      allow(membership).to receive(:role).and_return('admin')

      expect(dry_run.status).to eq(:no_change)
      expect(Onetime::ColonelAuditEvent).to have_received(:record_access).once.with(
        actor: actor,
        verb: 'membership.set_role',
        target: 'ur_member',
        result: 'preview',
        detail: { from: 'admin', to: 'admin', org_id: 'on_org_ext', outcome: 'no_change', dry_run: true },
      )
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
    end

    it 'still records a refusal, marked dry_run' do
      expect(dry_run(new_role: 'wizard').status).to eq(:invalid_role)
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: actor,
        verb: 'membership.set_role',
        target: 'ur_member',
        result: :failure,
        detail: { reason: 'invalid_role', from: nil, to: 'wizard', org_id: 'on_org_ext', dry_run: true },
      )
    end
  end

  describe 'sole-owner guardrail' do
    let(:owner_membership) do
      double(
        'OrganizationMembership',
        role: 'owner',
        active?: true,
        owner?: true,
      )
    end

    before do
      allow(Onetime::OrganizationMembership)
        .to receive(:find_by_org_customer).with('org-obj-1', 'cust-obj-1').and_return(owner_membership)
      allow(owner_membership).to receive(:change_role!).and_return(true)
    end

    it 'refuses to demote the last remaining owner (:last_owner, no change, ONE failure audit)' do
      allow(Onetime::OrganizationMembership).to receive(:active_for_org).with(org).and_return([owner_membership])

      result = described_class.new(org: org, customer: customer, new_role: 'admin', actor: actor).call

      expect(result.status).to eq(:last_owner)
      expect(owner_membership).not_to have_received(:change_role!)
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: actor,
        verb: 'membership.set_role',
        target: 'ur_member',
        result: :failure,
        detail: { reason: 'last_owner', from: 'owner', to: 'admin', org_id: 'on_org_ext' },
      )
    end

    it 'keeps setting the existing owner role idempotent for an anonymous customer' do
      allow(customer).to receive(:anonymous?).and_return(true)

      result = described_class.new(org: org, customer: customer, new_role: 'owner', actor: actor).call

      expect(result.status).to eq(:no_change)
      expect(owner_membership).not_to have_received(:change_role!)
    end

    it 'allows demoting an anonymous owner when another owner remains' do
      allow(customer).to receive(:anonymous?).and_return(true)
      other_owner = double('OrganizationMembership', owner?: true)
      allow(Onetime::OrganizationMembership)
        .to receive(:active_for_org).with(org).and_return([owner_membership, other_owner])

      result = described_class.new(org: org, customer: customer, new_role: 'admin', actor: actor).call

      expect(result.status).to eq(:success)
      expect(owner_membership).to have_received(:change_role!).with('admin')
    end
  end

  # --- Real materialization: proves can?('manage_org') flips via change_role! ---
  describe 'entitlement materialization (real membership)' do
    let(:org_objid) { 'org-setrole-mat-1' }

    # Stands in for the org side of materialize_for_role! — its entitlement set
    # includes manage_org, so an OWNER membership materializes it.
    let(:org_side) do
      instance_double(
        Onetime::Organization,
        objid: org_objid,
        extid: 'on_mat_ext',
        entitlements: %w[create_secrets api_access manage_members manage_org manage_billing],
      )
    end

    let(:real_membership) do
      m = Onetime::OrganizationMembership.new
      m.organization_objid = org_objid
      m.customer_objid = 'cust-obj-mat'
      m.role = 'member'
      m.save
      m
    end

    before do
      allow(Onetime::Organization).to receive(:load).with(org_objid).and_return(org_side)
      allow(Onetime::OrganizationMembership)
        .to receive(:find_by_org_customer).with(org_objid, 'cust-obj-mat').and_return(real_membership)
    end

    it 'flips can?(manage_org) false -> true when promoting member -> owner' do
      expect(real_membership.can?('manage_org')).to be false

      result = described_class.new(
        org: org_side, customer: customer_for(org_objid), new_role: 'owner', actor: actor
      ).call

      expect(result.status).to eq(:success)
      expect(real_membership.can?('manage_org')).to be true
    end

    def customer_for(_org_objid)
      double('Customer', objid: 'cust-obj-mat', extid: 'ur_mat_member', anonymous?: false)
    end
  end
end

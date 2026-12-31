# spec/unit/onetime/operations/org/delete_spec.rb
#
# frozen_string_literal: true

# Unit tests for Onetime::Operations::Org::Delete (#4204).
#
# TWO LAYERS, on purpose:
#
#   1. Mocked contract (no datastore) — every guardrail status, the negative
#      "a refusal writes and audits NOTHING" assertions, the exactly-once audit
#      event, the notification isolation, and above all THE TEARDOWN ORDER:
#      snapshot -> instances.remove -> destroy! -> default_org_id -> notify.
#      Order is asserted directly (a shared call log) rather than inferred,
#      because every one of those steps is a different kind of wrong when it
#      runs late: a snapshot taken after destroy! notifies nobody, and an
#      instances entry left behind is the exact drift the console recipe causes.
#
#   2. Real datastore (Valkey on 2163, see spec/config.test.yaml) — the
#      post-conditions that are unprovable with mocks: the org is really gone
#      from `Organization.instances` (the acceptance criterion for this ticket),
#      the memberships are gone, the owner's `default_org_id` is cleared with no
#      `bin/ots customers doctor --repair` pass, and a DRY RUN leaves every one
#      of those untouched.
#
# Layer 2 registers every object it creates and destroys them in `after`. It
# NEVER flushes — the test datastore is shared.
#
# Run: bundle exec rspec spec/unit/onetime/operations/org/delete_spec.rb

require 'spec_helper'
require 'onetime/models/colonel_audit_event'
require 'auth/operations/customers/purge_preflight'
require 'onetime/operations/org/delete'

RSpec.describe Onetime::Operations::Org::Delete do
  let(:actor) { 'ur_col_public_extid' } # PUBLIC identity (extid/email)

  describe 'mocked contract' do
    # Ordered log of every state-changing call the op makes, so the
    # snapshot -> remove -> destroy -> repair -> notify sequence is asserted
    # directly rather than inferred.
    let(:calls) { [] }

    let(:owner) do
      instance_double(
        Onetime::Customer,
        extid: 'ur_owner',
        objid: 'cust-obj-owner',
        email: 'owner@example.com',
        locale: 'en',
        default_org_id: 'org-obj-1',
      )
    end

    let(:member) do
      instance_double(
        Onetime::Customer,
        extid: 'ur_member',
        objid: 'cust-obj-member',
        email: 'member@example.com',
        locale: '',
        default_org_id: '',
      )
    end

    let(:org) do
      instance_double(
        Onetime::Organization,
        objid: 'org-obj-1',
        extid: 'on_org_ext',
        display_name: 'Acme',
        planid: 'free_v1',
        is_default: 'false',
        owner_id: 'cust-obj-owner',
        pending_invitation_count: 2,
      )
    end

    let(:instances) { double('Instances') }

    before do
      allow(Onetime::ColonelAuditEvent).to receive(:record)
      allow(OT).to receive(:info)
      allow(OT).to receive(:le)
      allow(OT).to receive(:ld)
      allow(OT).to receive(:default_locale).and_return('en')

      allow(org).to receive(:list_members) do
        calls << :list_members
        [owner, member]
      end
      allow(org).to receive(:domain_count).and_return(0)
      allow(org).to receive(:list_domains).and_return([])
      allow(org).to receive(:unlisted_owned_domains).and_return([])
      # `billing_live?`, NOT `active_subscription?` — the op asks the LIVENESS
      # question (see the past_due divergence in the real-datastore layer).
      # `org` is a verifying instance_double, so a stub of the wrong predicate
      # does not fall through silently: the op's call raises instead.
      allow(org).to receive(:billing_live?).and_return(false)
      allow(org).to receive(:destroy!) { calls << :destroy! }

      allow(Onetime::Organization).to receive(:instances).and_return(instances)
      allow(instances).to receive(:remove) { |objid| calls << [:instances_remove, objid] }

      allow(Onetime::Customer).to receive(:load).with('cust-obj-owner').and_return(owner)
      # Two orgs: the last_org guard must NOT trip on the happy path.
      allow(owner).to receive(:organization_instances)
        .and_return(double('Participation', to_a: [org, double('OtherOrg', objid: 'org-obj-2')]))
      allow(owner).to receive(:default_org_id=) { |value| calls << [:default_org_id=, value] }
      allow(owner).to receive(:save_fields).with(:default_org_id) { calls << :save_owner }

      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |template, payload, **|
        calls << [:enqueue, template, payload[:email_address]]
        true
      end
    end

    def build(**overrides)
      described_class.new(**{ org: org, actor: actor }.merge(overrides))
    end

    describe 'dry run (THE DEFAULT — this is a destructive verb)' do
      it 'defaults to a preview and mutates nothing' do
        result = build.call

        expect(result.status).to eq(:planned)
        expect(result.dry_run).to be(true)
        expect(calls).to eq([:list_members])
        expect(org).not_to have_received(:destroy!)
        expect(instances).not_to have_received(:remove)
      end

      it 'audits nothing on the preview path' do
        build.call

        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
      end

      it 'still reports what WOULD happen, so the plan and the receipt agree' do
        result = build.call

        expect(result.members.map { |m| m[:extid] }).to eq(%w[ur_owner ur_member])
        expect(result.members_notified).to eq(2)
        expect(result.default_org_cleared).to eq(['ur_owner'])
        expect(result.pending_invitations).to eq(2)
        expect(result.planid).to eq('free_v1')
        expect(result.owner_id).to eq('ur_owner')
        expect(result.owner_org_count).to eq(2)
      end
    end

    describe 'applied teardown' do
      it 'runs the steps in the ONE order that cannot lose data' do
        result = build(dry_run: false).call

        expect(result.status).to eq(:success)
        expect(calls).to eq(
          [
            :list_members,                          # snapshot BEFORE anything
            [:instances_remove, 'org-obj-1'],       # the step bin/console forgets
            :destroy!,
            [:default_org_id=, nil],                # the customer-row repair
            :save_owner,
            [:enqueue, :organization_deleted, 'owner@example.com'],
            [:enqueue, :organization_deleted, 'member@example.com'],
          ]
        )
      end

      it 'snapshots the recipients BEFORE destroy! empties the membership set' do
        build(dry_run: false).call

        expect(calls.index(:list_members)).to be < calls.index(:destroy!)
        expect(org).to have_received(:list_members).once
      end

      it 'records EXACTLY ONE audit event, public ids and counts only' do
        build(dry_run: false).call

        expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
          actor: actor,
          verb: 'organization.delete',
          target: 'on_org_ext',
          result: :success,
          detail: {
            display_name: 'Acme',
            planid: 'free_v1',
            members: 2,
            members_notified: 2,
            pending_invitations: 2,
            default_org_cleared: 1,
            forced: [],
          },
          # #4333: the teardown is irreversible and the org is gone, so the
          # write is fail-closed — an unwritable event raises instead of
          # returning :success with no trail.
          fail_closed: true,
        )
      end

      it 'clears default_org_id only for customers pointing at the dead org' do
        result = build(dry_run: false).call

        # The member's pointer is blank, so it is never written — `member` has
        # no `default_org_id=` stub at all, and a write would raise here.
        expect(result.default_org_cleared).to eq(['ur_owner'])
        expect(calls.count { |c| c.is_a?(Array) && c.first == :default_org_id= }).to eq(1)
      end

      it 'defaults the mail locale when a member carries a blank one' do
        build(dry_run: false).call

        expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email)
          .with(:organization_deleted, hash_including(locale: 'en'), any_args).twice
      end

      it 'names the acting identity in the notification by default' do
        build(dry_run: false).call

        expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email)
          .with(:organization_deleted, hash_including(deleted_by: actor), any_args).twice
      end

      it 'lets an adapter override deleted_by (the customer-facing wording)' do
        build(dry_run: false, deleted_by: 'someone@example.com').call

        expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email)
          .with(:organization_deleted, hash_including(deleted_by: 'someone@example.com'), any_args)
          .twice
      end
    end

    # Self-service — a user-triggered close-account cannot write to the
    # count-capped operator trail. The op routes to the security trail
    # (fail-open); an unhandled raise mid-teardown skips the AuditedFailure
    # record, so a purge loop cannot flush operator history via failure
    # events either.
    describe 'self-service routing' do
      before { allow(Onetime::ColonelAuditEvent).to receive(:record_security) }

      it 'routes the applied event to the security trail (fail-open, not the operator trail)' do
        build(dry_run: false, self_service: true).call

        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          actor: actor,
          verb: 'organization.delete',
          target: 'on_org_ext',
          result: :success,
          detail: {
            display_name: 'Acme',
            planid: 'free_v1',
            members: 2,
            members_notified: 2,
            pending_invitations: 2,
            default_org_cleared: 1,
            forced: [],
          },
        )
        # The operator trail is off-limits on this path.
        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
      end

      it 'suppresses the AuditedFailure record on a raised teardown' do
        allow(org).to receive(:destroy!).and_raise(Onetime::Problem, 'redis down')

        expect { build(dry_run: false, self_service: true).call }
          .to raise_error(Onetime::Problem, /redis down/)

        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
        expect(Onetime::ColonelAuditEvent).not_to have_received(:record_security)
      end
    end

    describe 'post-destroy failures never undo a committed delete' do
      it 'isolates a failing notification: the rest still send, the delete stands' do
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |_t, payload, **|
          raise StandardError, 'queue down' if payload[:email_address] == 'owner@example.com'

          calls << [:enqueue, payload[:email_address]]
          true
        end

        result = build(dry_run: false).call

        expect(result.status).to eq(:success)
        expect(result.members_notified).to eq(1)
        expect(calls).to include([:enqueue, 'member@example.com'])
      end

      it 'isolates a failing default_org_id repair' do
        allow(owner).to receive(:save_fields).and_raise(StandardError, 'redis blip')

        result = build(dry_run: false).call

        expect(result.status).to eq(:success)
        expect(result.default_org_cleared).to eq([])
        expect(OT).to have_received(:le).with(/Failed to clear default_org_id/)
      end
    end

    describe 'guardrails' do
      it 'refuses on domains and lists them for the remediation' do
        allow(org).to receive(:domain_count).and_return(1)
        allow(org).to receive(:list_domains)
          .and_return([double('Domain', display_domain: 'a.example.com')])

        result = build(dry_run: false).call

        expect(result.status).to eq(:has_domains)
        expect(result.domain_count).to eq(1)
        expect(result.domains).to eq(['a.example.com'])
      end

      it 'checks domains BEFORE anything mutates (destroy! raises on them)' do
        allow(org).to receive(:domain_count).and_return(1)
        allow(org).to receive(:list_domains)
          .and_return([double('Domain', display_domain: 'a.example.com')])

        build(dry_run: false).call

        expect(instances).not_to have_received(:remove)
        expect(org).not_to have_received(:destroy!)
      end

      # The count is what destroy! refuses on; list_domains compacts stale
      # entries away. Guarding on the NAMES would let this org through and blow
      # up inside destroy! — after instances.remove had already run.
      it 'refuses on a domains collection whose records no longer load' do
        allow(org).to receive(:domain_count).and_return(1)
        allow(org).to receive(:list_domains).and_return([])

        result = build(dry_run: false).call

        expect(result.status).to eq(:has_domains)
        expect(result.domain_count).to eq(1)
        expect(result.domains).to be_empty
        expect(org).not_to have_received(:destroy!)
      end

      it 'refuses a default workspace — the rule the UI enforced alone' do
        allow(org).to receive(:is_default).and_return('true')

        result = build(dry_run: false).call

        expect(result.status).to eq(:is_default)
        expect(result.is_default).to be(true)
        expect(org).not_to have_received(:destroy!)
      end

      it 'treats a non-"true" is_default as NOT default (conservative boolean)' do
        allow(org).to receive(:is_default).and_return('false')

        expect(build(dry_run: false).call.status).to eq(:success)
      end

      it 'refuses an org whose subscription is still live, and never calls Stripe' do
        allow(org).to receive(:billing_live?).and_return(true)

        result = build(dry_run: false).call

        expect(result.status).to eq(:active_subscription)
        expect(org).not_to have_received(:destroy!)
      end

      it "refuses when the org is the owner's only one" do
        allow(owner).to receive(:organization_instances)
          .and_return(double('Participation', to_a: [org]))

        result = build(dry_run: false).call

        expect(result.status).to eq(:last_org)
        expect(result.owner_org_count).to eq(1)
        expect(org).not_to have_received(:destroy!)
      end

      # The guard asks what is LEFT, not how many rows exist: an owner who is
      # not a member of the org being deleted (org doctor check 2) still has
      # their other workspace afterwards.
      it 'counts what the owner keeps, not what they have' do
        allow(owner).to receive(:organization_instances)
          .and_return(double('Participation', to_a: [double('OtherOrg', objid: 'org-obj-2')]))

        expect(build(dry_run: false).call.status).to eq(:success)
      end

      it 'declines to speak when the owner cannot be resolved (org doctor check 1)' do
        allow(org).to receive(:owner_id).and_return('')
        allow(Onetime::OrganizationMembership).to receive(:active_for_org).with(org).and_return([])

        result = build(dry_run: false).call

        expect(result.status).to eq(:success)
        expect(result.owner_id).to be_nil
        expect(result.owner_org_count).to eq(0)
      end

      # An orphaned org resolves to nil; a RAISING lookup is not an orphaned
      # org. Swallowing the raise would read a transient datastore error as
      # "nobody to strand" and wave the delete past the guard — fail closed
      # instead, before any mutation, with the one failure audit the
      # audit_failures wrapper writes.
      it 'fails CLOSED when the owner lookup raises, deleting nothing' do
        allow(Onetime::Customer).to receive(:load)
          .and_raise(Familia::Problem, 'datastore hiccup')

        expect { build(dry_run: false).call }.to raise_error(Familia::Problem)

        expect(org).not_to have_received(:destroy!)
        expect(instances).not_to have_received(:remove)
        expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
          hash_including(result: :failure)
        )
      end

      it 'audits NOTHING on a refusal (a customer can drive this path at will)' do
        allow(org).to receive(:is_default).and_return('true')

        build(dry_run: false).call

        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
      end
    end

    describe 'drifted domain membership (owners says ours, collection lost it)' do
      # `unlisted_owned_domains` returns loaded CustomDomain records; only
      # #display_domain is used here.
      def drifted_domain(name)
        instance_double(Onetime::CustomDomain, display_domain: name)
      end

      # THE restored invariant (#4196 follow-up): every refusal is read-only,
      # and a preview and an applied run return the same status for the same
      # org. Drift is detected, never repaired — the remediation is
      # operator-side (`bin/ots domains doctor --all --repair`).
      it 'refuses with :drifted_domains and mutates NOTHING, preview and apply alike' do
        drifted = drifted_domain('drifted.example.com')
        allow(org).to receive(:unlisted_owned_domains).and_return([drifted])

        [true, false].each do |dry_run|
          result = build(dry_run: dry_run).call

          expect(result.status).to eq(:drifted_domains)
          expect(result.drifted_domains).to eq(['drifted.example.com'])
        end

        expect(calls).not_to include(:destroy!)
        expect(calls.none? { |call| call.is_a?(Array) && call.first == :instances_remove }).to be(true)
      end

      it 'lets :has_domains win — visible domains are the actionable message' do
        allow(org).to receive(:domain_count).and_return(1)
        allow(org).to receive(:list_domains).and_return([drifted_domain('listed.example.com')])
        allow(org).to receive(:unlisted_owned_domains).and_return([drifted_domain('drifted.example.com')])

        expect(build(dry_run: false).call.status).to eq(:has_domains)
      end
    end

    describe 'force flags' do
      it 'unlocks only the guard it names — force_default leaves billing refused' do
        allow(org).to receive(:is_default).and_return('true')
        allow(org).to receive(:billing_live?).and_return(true)

        result = build(dry_run: false, force_default: true).call

        expect(result.status).to eq(:active_subscription)
        expect(org).not_to have_received(:destroy!)
      end

      it 'applies once every tripped guard has its own override' do
        allow(org).to receive(:is_default).and_return('true')
        allow(org).to receive(:billing_live?).and_return(true)

        result = build(dry_run: false, force_default: true, force_subscription: true).call

        expect(result.status).to eq(:success)
        expect(org).to have_received(:destroy!)
      end

      it 'records WHICH overrides were exercised, so the trail shows the decision' do
        allow(org).to receive(:is_default).and_return('true')

        build(dry_run: false, force_default: true).call

        expect(Onetime::ColonelAuditEvent).to have_received(:record)
          .with(hash_including(detail: hash_including(forced: ['is_default'])))
      end

      it 'never claims an override that was not needed' do
        build(dry_run: false, force_default: true, force_subscription: true).call

        expect(Onetime::ColonelAuditEvent).to have_received(:record)
          .with(hash_including(detail: hash_including(forced: [])))
      end

      it 'has no override for :last_org or :has_domains' do
        allow(owner).to receive(:organization_instances)
          .and_return(double('Participation', to_a: [org]))
        allow(org).to receive(:is_default).and_return('true')

        result = build(dry_run: false, force_default: true, force_subscription: true).call

        expect(result.status).to eq(:last_org)
      end
    end

    describe 'account-purge context' do
      let(:purge_context) do
        Auth::Operations::Customers::PurgePreflight::AccountPurgeContext.allocate.tap do |context|
          allow(context).to receive(:customer_objid).and_return(owner.objid)
          allow(context).to receive(:authorized_for?).with(org).and_return(true)
        end
      end

      before do
        allow(org).to receive(:is_default).and_return('true')
        allow(owner).to receive(:organization_instances)
          .and_return(double('Participation', to_a: [org]))
      end

      it 'bypasses only the default and last-org guards after strict revalidation' do
        result = build(dry_run: false, account_purge_context: purge_context).call

        expect(result.status).to eq(:success)
        expect(org).to have_received(:destroy!)
        expect(Onetime::ColonelAuditEvent).to have_received(:record).with(
          hash_including(detail: hash_including(
            forced: contain_exactly('account_purge:is_default', 'account_purge:last_org'),
          )),
        )
      end

      it 'reports no member notification in an authorized purge preview' do
        result = build(account_purge_context: purge_context).call

        expect(result.status).to eq(:planned)
        expect(result.members_notified).to eq(0)
        expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
      end

      it 'does not notify the departing sole member during an authorized account purge' do
        result = build(dry_run: false, account_purge_context: purge_context).call

        expect(result.status).to eq(:success)
        expect(result.members_notified).to eq(0)
        expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
        expect(Onetime::ColonelAuditEvent).to have_received(:record).with(
          hash_including(detail: hash_including(members_notified: 0)),
        )
      end

      it 'does not bypass domain or billing guardrails' do
        allow(org).to receive(:domain_count).and_return(1)
        expect(build(dry_run: false, account_purge_context: purge_context).call.status).to eq(:has_domains)

        allow(org).to receive(:domain_count).and_return(0)
        allow(org).to receive(:billing_live?).and_return(true)
        expect(build(dry_run: false, account_purge_context: purge_context).call.status)
          .to eq(:active_subscription)
      end

      it 'refuses an invalid or mismatched account-purge capability' do
        invalid_context = Auth::Operations::Customers::PurgePreflight::AccountPurgeContext.allocate
        allow(invalid_context).to receive(:customer_objid).and_return('cust-other')
        allow(invalid_context).to receive(:authorized_for?).and_return(false)

        result = build(dry_run: false, account_purge_context: invalid_context).call

        expect(result.status).to eq(:account_purge_invalid)
        expect(org).not_to have_received(:destroy!)
      end
    end

    describe 'failure auditing (AuditedFailure)' do
      it 'records one result: failure and re-raises when the teardown blows up' do
        allow(org).to receive(:destroy!).and_raise(Onetime::Problem, 'boom')

        expect { build(dry_run: false).call }.to raise_error(Onetime::Problem, 'boom')

        expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
          hash_including(
            verb: 'organization.delete',
            target: 'on_org_ext',
            result: :failure,
          )
        )
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Layer 2 — real datastore. Proves the post-conditions the mocked layer cannot:
  # the instances-zset removal (this ticket's headline acceptance criterion) and
  # the default_org_id repair that keeps `customers doctor` clean with no
  # --repair pass.
  # ---------------------------------------------------------------------------
  describe 'real datastore', :datastore do
    let(:suffix) { "#{Familia.now.to_i}_#{SecureRandom.hex(4)}" }

    before do
      # Layer 2 exercises the WRITE path, not the audit model or the mailer.
      allow(Onetime::ColonelAuditEvent).to receive(:record)
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)

      @customers = []
      @orgs      = []

      @owner = track_customer(Onetime::Customer.create!(email: "org_del_a_#{suffix}@onetimesecret.com"))

      @org = Onetime::Organization.create!("Del #{suffix}", @owner)
      # A SECOND org, so the :last_org guard does not trip: this spec is about
      # the teardown, and that guard has its own coverage above.
      @keeper = Onetime::Organization.create!("Keep #{suffix}", @owner)
      @orgs.concat([@org, @keeper])

      # The dirty pointer a hand-run destroy! leaves behind.
      @owner.default_org_id = @org.objid
      @owner.save
    end

    after do
      @orgs.each do |org|
        @customers.each do |cust|
          membership = Onetime::OrganizationMembership.find_by_org_customer(org.objid, cust.objid)
          membership.destroy! if membership.respond_to?(:exists?) && membership.exists?
        end
        org.destroy! if org.exists?
      rescue StandardError => ex
        warn "[org delete spec] org cleanup failed: #{ex.class}: #{ex.message}"
      end
      @customers.each do |cust|
        cust.destroy! if cust.exists?
      rescue StandardError => ex
        warn "[org delete spec] customer cleanup failed: #{ex.class}: #{ex.message}"
      end
    end

    def track_customer(cust)
      @customers << cust
      cust
    end

    def delete(**overrides)
      described_class.new(**{ org: @org, actor: actor, dry_run: false }.merge(overrides)).call
    end

    def in_instances?(objid)
      Onetime::Organization.instances.revrangeraw(0, -1).include?(objid)
    end

    it 'removes the org from Organization.instances (the console-recipe gap)' do
      objid = @org.objid
      expect(in_instances?(objid)).to be(true)

      expect(delete.status).to eq(:success)

      expect(in_instances?(objid)).to be(false)
      expect(Onetime::Organization.load(objid)).to be_nil
    end

    it 'tears down the membership with the org' do
      delete

      membership = Onetime::OrganizationMembership.find_by_org_customer(@org.objid, @owner.objid)
      expect(membership.nil? || !membership.exists?).to be(true)
    end

    it 'clears materialized membership state with the org' do
      membership = Onetime::OrganizationMembership.find_by_org_customer(@org.objid, @owner.objid)
      membership.materialized_entitlements.add('api_access')
      membership.entitlements_plan.add('api_access')
      membership.entitlements_grants.add('custom_branding')
      membership.entitlements_revokes.add('manage_billing')

      delete

      expect(membership.materialized_entitlements.to_a).to be_empty
      expect(membership.entitlements_plan.to_a).to be_empty
      expect(membership.entitlements_grants.to_a).to be_empty
      expect(membership.entitlements_revokes.to_a).to be_empty
    end

    it "clears the owner's default_org_id — no customers doctor --repair needed" do
      result = delete

      expect(result.default_org_cleared).to eq([@owner.extid])
      expect(Onetime::Customer.load(@owner.objid).default_org_id.to_s).to be_empty
    end

    # The members are loaded before the teardown. Saving such a copy whole
    # would write its other fields back as they were then.
    it "writes the pointer alone, not the rest of the owner's record" do
      @owner.regenerate_apitoken
      allow(@org).to receive(:destroy!).and_wrap_original do |original, *args|
        changed = Onetime::Customer.load(@owner.objid)
        changed.last_password_update!(1_800_000_000)
        changed.discard_apitoken!
        original.call(*args)
      end

      expect(delete.default_org_cleared).to eq([@owner.extid])

      stored = Onetime::Customer.load(@owner.objid)
      expect(stored.default_org_id.to_s).to be_empty
      expect(stored.apitoken.to_s).to be_empty
      expect(stored.last_password_update.to_i).to eq(1_800_000_000)
    end

    it 'leaves EVERYTHING untouched on a dry run' do
      objid = @org.objid

      result = delete(dry_run: true)

      expect(result.status).to eq(:planned)
      expect(in_instances?(objid)).to be(true)
      expect(Onetime::Organization.load(objid)).not_to be_nil
      expect(Onetime::Customer.load(@owner.objid).default_org_id).to eq(objid)
    end

    it "does not touch the owner's other organizations" do
      delete

      expect(in_instances?(@keeper.objid)).to be(true)
      expect(Onetime::Organization.load(@keeper.objid)).not_to be_nil
    end

    # Drift is index state, so it only reproduces against real keys. Each index
    # is written by hand so the exact shape under test is staged, not inferred.
    describe 'domain drift' do
      before do
        @domains     = []
        @owners_keys = []
      end

      after do
        @owners_keys.each do |key|
          Onetime::CustomDomain.owners.remove(key)
        rescue StandardError => ex
          warn "[org delete spec] owners cleanup failed: #{ex.class}: #{ex.message}"
        end
        @domains.each do |domain|
          domain.destroy! if domain.exists?
        rescue StandardError => ex
          warn "[org delete spec] domain cleanup failed: #{ex.class}: #{ex.message}"
        end
      end

      # A real CustomDomain pointing at @org via org_id, deliberately absent
      # from BOTH the domains collection and the owners hashkey — callers opt
      # into each index to stage the state under test.
      def create_domain(display_domain)
        domain = Onetime::CustomDomain.parse(display_domain, @org.objid)
        domain.save
        @domains << domain
        domain
      end

      def put_owners_entry(key, org_id)
        Onetime::CustomDomain.owners.put(key, org_id)
        @owners_keys << key
      end

      def expect_org_intact
        expect(@org.exists?).to be(true)
        expect(in_instances?(@org.objid)).to be(true)
        expect(@org.member?(@owner)).to be(true)
      end

      it 'refuses a drifted domain READ-ONLY — preview and apply report the same' do
        domain = create_domain("drifted-#{suffix}.example.com")
        put_owners_entry(domain.to_s, @org.objid)

        expect(@org.domain_count).to eq(0) # precondition: the collection drifted

        [true, false].each do |dry_run|
          result = delete(dry_run: dry_run)

          expect(result.status).to eq(:drifted_domains)
          expect(result.drifted_domains).to include("drifted-#{suffix}.example.com")
        end

        # Nothing was repaired or guessed: the domain stays out of the
        # collection (the remediation is bin/ots domains doctor --all --repair,
        # operator-side) and the org is untouched.
        expect(@org.domain?(domain)).to be(false)
        expect_org_intact
      end
    end

    # The billing guardrail, driven through a REAL Organization so the
    # predicate itself is under test rather than stubbed. The mocked layer
    # above can only assert "billing_live? true => refusal"; it cannot say
    # which statuses are live, which is exactly where the bug lived.
    describe 'the billing guardrail over real subscription statuses' do
      def set_status(status)
        @org.subscription_status = status
        @org.save
      end

      # THE REGRESSION. The guard used to read active_subscription?
      # (active/trialing only), so a delinquent-but-live subscription deleted
      # cleanly while Stripe kept retrying the card — the support incident the
      # op's own docstring names. These two examples go red the moment
      # billing_live? is "simplified" back into active_subscription?.
      %w[past_due unpaid].each do |status|
        # Split from the refusal below on purpose: this one names the split
        # that made the original bug invisible (the entitlement predicate says
        # "not paying", so the org looks deletable), and the next one proves
        # the op actually acts on it. Either can rot independently.
        it "'#{status}' is not an entitlement, but it IS live billing" do
          set_status(status)

          expect(@org.active_subscription?).to be(false)
          expect(@org.billing_live?).to be(true)
        end

        it "refuses a '#{status}' org — delinquent is not gone" do
          set_status(status)

          result = delete

          expect(result.status).to eq(:active_subscription)
          expect(result.active_subscription).to be(true)
          expect(in_instances?(@org.objid)).to be(true)
          expect(Onetime::Organization.load(@org.objid)).not_to be_nil
        end

        it "still applies for '#{status}' once --force-subscription is given" do
          set_status(status)

          expect(delete(force_subscription: true).status).to eq(:success)
        end
      end

      it "refuses an 'active' org (the case that already worked)" do
        set_status('active')

        expect(delete.status).to eq(:active_subscription)
      end

      # The guard is not simply always-on: these three statuses delete.
      # 'canceled' is over; 'incomplete'/'incomplete_expired' never billed and
      # Stripe expires them itself, so tripping a customer-facing delete button
      # on an abandoned checkout would cost more than the orphan it prevents.
      # This is a DELIBERATE exclusion — widening LIVE_SUBSCRIPTION_STATUSES to
      # cover them should fail here first.
      %w[canceled incomplete incomplete_expired].each do |status|
        it "deletes a '#{status}' org — nothing is billing" do
          set_status(status)

          result = delete

          expect(result.status).to eq(:success)
          expect(result.active_subscription).to be(false)
          expect(in_instances?(@org.objid)).to be(false)
        end
      end
    end
  end
end

# spec/cli/org_doctor_command_spec.rb
#
# frozen_string_literal: true

# Covers the `bin/ots org doctor --repair` owner-promotion path (#3907):
# owner_id is repaired into objid space, and created_by follows ONLY when the
# stored value is the promoted owner's own legacy identity (custid/email).
# A different person's created_by is transfer-style audit state (D32) and must
# survive the repair untouched.
#
# Lives in its own file rather than org_command_spec.rb: these examples need a
# REAL datastore (the candidate search walks the members sorted set and the
# membership through-model, which mocks satisfy vacuously — same rationale as
# spec/support/helpers/org_doctor_invariants.rb), while org_command_spec.rb is
# the mocked arg/output surface.
#
# The examples drive check_owner_exists directly (via #send) instead of the
# full CLI `call`: the repair semantics are the unit under test; argument
# parsing, boot, and output rendering are covered elsewhere.
#
# Deliberately NOT `type: :cli`: that lane's before-hook (cli_spec_helper.rb)
# mocks Familia.dbclient and stubs Customer.instances with doubles, which
# would sever these examples from the datastore they exist to hit.
#
# Fixtures are DISCRIMINATING on purpose: a fresh customer has custid == objid
# (Customer#init defaults custid ||= objid), so only an owner whose custid
# diverged — the legacy v1 email-custid shape — can tell objid writes apart
# from custid writes. Same pattern as the unit create spec.
#
# Run: bundle exec rspec spec/cli/org_doctor_command_spec.rb

require_relative 'cli_spec_helper'

RSpec.describe 'Org Doctor Command owner repair' do
  describe 'real datastore', :datastore do
    let(:suffix) { "#{Familia.now.to_i}_#{SecureRandom.hex(4)}" }
    let(:command) { Onetime::CLI::OrgDoctorCommand.new }
    let(:report) { { checked: 0, healthy: 0, issues: [], repaired: [] } }

    before do
      @customers = []
      @orgs      = []
    end

    after do
      @orgs.each do |org|
        @customers.each do |cust|
          membership = Onetime::OrganizationMembership.find_by_org_customer(org.objid, cust.objid)
          membership.destroy! if membership.respond_to?(:exists?) && membership.exists?
        end
        org.destroy! if org.exists?
      rescue StandardError => ex
        warn "[org doctor spec] org cleanup failed: #{ex.class}: #{ex.message}"
      end
      @customers.each do |cust|
        cust.destroy! if cust.exists?
      rescue StandardError => ex
        warn "[org doctor spec] customer cleanup failed: #{ex.class}: #{ex.message}"
      end

      # A warning does not fail the example, and the datastore is shared: an
      # organization left behind is there for every later spec.
      expect(@orgs.select(&:exists?).map(&:extid)).to be_empty
    end

    def track_customer(cust)
      @customers << cust
      cust
    end

    # A customer in the legacy v1 shape: custid diverged from objid to the
    # email. This is the only shape that can distinguish objid writes from
    # custid writes.
    def create_legacy_customer(email)
      cust        = track_customer(Onetime::Customer.create!(email: email))
      cust.custid = cust.email
      cust.save
      cust
    end

    # An org in the legacy on-disk shape: BOTH audit fields hold the creator's
    # email-shaped custid (owner_id == created_by == email, chore Branch 1 —
    # consistent but in the wrong space). Customer.load(email) misses, so
    # doctor check 1 fires and the repair path engages.
    def break_org_to_legacy_shape(org, creator)
      org.owner_id   = creator.custid
      org.created_by = creator.custid
      org.save
      org
    end

    def run_owner_repair(org)
      issues = []
      command.send(:check_owner_exists, org, issues, report, repair: true)
      issues
    end

    context 'with an anonymous owner record' do
      let(:owner) { create_legacy_customer("doctor_anon_#{suffix}@onetimesecret.com") }
      let!(:org) do
        organization = Onetime::Organization.create!("Doctor Anonymous #{suffix}", owner)
        @orgs << organization
        organization
      end

      before do
        allow(Onetime::Customer).to receive(:load).and_call_original
        allow(Onetime::Customer).to receive(:load).with(owner.objid).and_return(owner)
        allow(owner).to receive(:anonymous?).and_return(true)
      end

      # The scan reads org.members in score order, and a check that takes the
      # first owner record would stop at this customer. Its score is set here
      # because two members who joined in the same second have no fixed order.
      def list_first(org, customer)
        org.members.add(customer, 0)
        expect(org.members.first).to eq(customer.objid)
      end

      it 'skips the anonymous candidate in both the report and the repair' do
        eligible = track_customer(Onetime::Customer.create!(email: "eligible_#{suffix}@onetimesecret.com"))
        Onetime::OrganizationMembership.ensure_membership(org, eligible, role: 'owner')
        break_org_to_legacy_shape(org, owner)
        list_first(org, owner)

        issues = run_owner_repair(org)

        expect(issues.first[:candidate][:extid]).to eq(eligible.extid)
        expect(Onetime::Organization.load(org.objid).owner_id).to eq(eligible.objid)
      end

      it 'leaves a missing owner unrepaired when the only candidate is anonymous' do
        break_org_to_legacy_shape(org, owner)

        expect(run_owner_repair(org).first[:repairable]).to be(false)
        expect(report[:repaired]).to be_empty
        expect(Onetime::Organization.load(org.objid).owner_id).to eq(owner.custid)
      end

      it 'reports an existing anonymous owner without backfilling membership' do
        allow(org).to receive(:member?).with(owner).and_return(false)
        expect(org).not_to receive(:add_members_instance)

        issues = run_owner_repair(org)
        command.send(:check_owner_in_members, org, issues, report, repair: true)

        expect(issues).to contain_exactly(hash_including(repairable: false, message: /anonymous/))
        expect(report[:repaired]).to be_empty
      end

      it 'names the transfer command when no member can take over from an anonymous owner' do
        issue = run_owner_repair(org).first

        expect(issue[:repairable]).to be(false)
        expect(issue[:repair_action]).to include("organizations transfer-ownership #{org.extid}")
        expect(Onetime::Organization.load(org.objid).owner_id).to eq(owner.objid)
      end

      context 'when another member is recorded as an owner' do
        let(:eligible) do
          track_customer(Onetime::Customer.create!(email: "doctor_anon_peer_#{suffix}@onetimesecret.com"))
        end

        before do
          Onetime::OrganizationMembership.ensure_membership(org, eligible, role: 'owner')
          list_first(org, owner)
        end

        it 'offers that member as the repair and writes nothing without --repair' do
          issues = []
          command.send(:check_owner_exists, org, issues, report, repair: false)

          expect(issues).to contain_exactly(
            hash_including(
              repairable: true,
              message: /anonymous/,
              candidate: hash_including(extid: eligible.extid),
            ),
          )
          expect(issues.first[:repair_action]).to include(eligible.extid)
          expect(report[:repaired]).to be_empty
          expect(Onetime::Organization.load(org.objid).owner_id).to eq(owner.objid)
        end

        it 'promotes that member in place of the anonymous owner with --repair' do
          run_owner_repair(org)

          expect(Onetime::Organization.load(org.objid).owner_id).to eq(eligible.objid)
          expect(report[:repaired]).to contain_exactly(
            hash_including(action: :owner_promoted, new_owner_extid: eligible.extid),
          )
        end
      end
    end

    it 'migrates BOTH owner_id and created_by to objid when the promoted owner IS the creator' do
      legacy = create_legacy_customer("doctor_same_#{suffix}@onetimesecret.com")
      org    = Onetime::Organization.create!("Doctor Same #{suffix}", legacy)
      @orgs << org
      break_org_to_legacy_shape(org, legacy)

      run_owner_repair(org)

      # Assert on a FRESH load: an in-memory setter can mask a failed save.
      reloaded = Onetime::Organization.load(org.objid)
      expect(reloaded.owner_id).to eq(legacy.objid)
      expect(reloaded.owner_id).not_to eq(legacy.custid)
      expect(reloaded.created_by).to eq(legacy.objid)
      expect(reloaded.created_by).to eq(reloaded.owner_id) # chore Branch 1

      expect(report[:repaired].size).to eq(1)
      expect(report[:repaired].first).to include(
        action: :owner_promoted,
        created_by_migrated: true,
      )
    end

    it 'repairs owner_id but leaves a DIFFERENT person\'s created_by untouched (D32)' do
      creator  = create_legacy_customer("doctor_creator_#{suffix}@onetimesecret.com")
      promotee = track_customer(
        Onetime::Customer.create!(email: "doctor_promotee_#{suffix}@onetimesecret.com"),
      )
      creator_email = creator.custid

      org = Onetime::Organization.create!("Doctor Diff #{suffix}", creator)
      @orgs << org
      Onetime::OrganizationMembership.ensure_membership(org, promotee, role: 'owner')
      break_org_to_legacy_shape(org, creator)

      # The creator is gone — that is WHY check 1 fails and why the only
      # eligible candidate is a different person.
      creator.destroy!

      run_owner_repair(org)

      reloaded = Onetime::Organization.load(org.objid)
      expect(reloaded.owner_id).to eq(promotee.objid)
      # Audit state preserved: created_by still names the (deleted) creator.
      expect(reloaded.created_by).to eq(creator_email)

      expect(report[:repaired].size).to eq(1)
      expect(report[:repaired].first).to include(
        action: :owner_promoted,
        created_by_migrated: false,
      )
    end

    it 'does not rewrite a created_by already in objid space (no-op migration)' do
      legacy = create_legacy_customer("doctor_objid_#{suffix}@onetimesecret.com")
      org    = Onetime::Organization.create!("Doctor Objid #{suffix}", legacy)
      @orgs << org
      # owner_id broken to the email, but created_by already correct.
      org.owner_id = legacy.custid
      org.save

      run_owner_repair(org)

      reloaded = Onetime::Organization.load(org.objid)
      expect(reloaded.owner_id).to eq(legacy.objid)
      expect(reloaded.created_by).to eq(legacy.objid)
      expect(report[:repaired].first).to include(created_by_migrated: false)
    end
  end
end

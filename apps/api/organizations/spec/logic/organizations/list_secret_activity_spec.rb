# apps/api/organizations/spec/logic/organizations/list_secret_activity_spec.rb
#
# frozen_string_literal: true

# Authorization and shape coverage for the secret-activity endpoint (#3633).
#
# The trail's write-side fidelity (completeness, accuracy, isolation,
# containment) is covered in
# apps/api/v2/spec/models/organization_secret_activity_spec.rb. This spec pins
# the read side: only authenticated, active members whose membership grants
# the `audit_logs` entitlement can read a trail, and pagination inputs are
# clamped server-side.
#
# Run: pnpm run test:rspec apps/api/organizations/spec/logic/organizations/list_secret_activity_spec.rb

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'organizations/logic'

RSpec.describe OrganizationAPI::Logic::Organizations::ListSecretActivity do
  let(:customer) do
    instance_double(
      Onetime::Customer,
      objid: 'cust-123',
      custid: 'cust-123',
      extid: 'ext-cust-123',
      email: 'admin@example.com',
      anonymous?: false,
      account_verified?: true, mailbox_verified?: true,
      role: 'customer',
      'role?': false
    )
  end

  # Full actor objids (never truncated in the trail — NIST AU-3/PCI 10.2.2).
  # 'cust-gone-456' models a since-removed member: its objid stays in the
  # trail but no longer resolves through the org-membership join.
  let(:sample_events) do
    [
      { 'kind' => 'revealed', 'at' => 1_783_200_100.0, 'receipt' => 'rcpt2', 'secret' => 'scrt2',
        'actor_id' => 'cust-actor-789' },
      { 'kind' => 'created',  'at' => 1_783_200_000.0, 'receipt' => 'rcpt1', 'secret' => 'scrt1',
        'actor_id' => 'cust-gone-456' },
    ]
  end

  let(:organization) do
    instance_double(
      Onetime::Organization,
      objid: 'org-123',
      extid: 'ext-org-123',
      planid: 'identity_plus'
    )
  end

  let(:membership) do
    instance_double(
      Onetime::OrganizationMembership,
      active?: true,
      can?: true,
      org_scoped?: true
    )
  end

  let(:actor_customer) do
    instance_double(
      Onetime::Customer,
      objid: 'cust-actor-789',
      extid: 'ext-cust-actor-789',
      email: 'actor@example.com'
    )
  end

  let(:actor_membership) do
    instance_double(
      Onetime::OrganizationMembership,
      active?: true,
      customer: actor_customer
    )
  end

  let(:session) { { 'csrf' => 'test-csrf-token' } }

  let(:strategy_result) do
    double('StrategyResult',
      session: session,
      user: customer,
      authenticated?: true,
      metadata: {})
  end

  let(:params) { { 'extid' => 'ext-org-123' } }

  subject(:logic) { described_class.new(strategy_result, params) }

  before do
    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(OT).to receive(:li)
    allow(OT).to receive(:lw)
    allow(OT).to receive(:le)

    allow(Onetime::Organization).to receive(:find_by_extid)
      .with('ext-org-123')
      .and_return(organization)
    # Unknown/removed actors (e.g. 'cust-gone-456') fall through to nil.
    allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
      .and_return(nil)
    allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
      .with('org-123', 'cust-123')
      .and_return(membership)
    allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
      .with('org-123', 'cust-actor-789')
      .and_return(actor_membership)
    allow(organization).to receive_messages(secret_activity_page_with_total: [sample_events, 2], secret_activity_trimmed?: false)
  end

  describe 'authorization' do
    it 'requires the audit_logs entitlement, not mere membership' do
      logic.process_params
      expect(membership).to receive(:can?).with('audit_logs').and_return(true)

      expect { logic.raise_concerns }.not_to raise_error
    end

    # RISK-2026-08-14-M06: the trail spans every custom domain of the
    # organization, so a membership scoped to one domain does not reach it.
    it 'rejects a domain-scoped member even when audit_logs is granted' do
      allow(membership).to receive(:org_scoped?).and_return(false)

      logic.process_params
      expect { logic.raise_concerns }.to raise_error(OT::FormError, /organization-wide/)
    end

    it 'rejects members whose plan/role does not grant audit_logs' do
      allow(membership).to receive(:can?).with('audit_logs').and_return(false)

      logic.process_params
      expect { logic.raise_concerns }.to raise_error(Onetime::EntitlementRequired)
    end

    it 'rejects non-members' do
      allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
        .and_return(nil)

      logic.process_params
      expect { logic.raise_concerns }.to raise_error(Onetime::Forbidden)
    end

    it 'rejects inactive memberships' do
      allow(membership).to receive(:active?).and_return(false)

      logic.process_params
      expect { logic.raise_concerns }.to raise_error(Onetime::Forbidden)
    end

    it 'rejects anonymous callers before touching the organization' do
      allow(customer).to receive(:anonymous?).and_return(true)

      logic.process_params
      expect { logic.raise_concerns }.to raise_error(Onetime::FormError)
      expect(Onetime::Organization).not_to have_received(:find_by_extid)
    end

    it 'raises not-found for an unknown organization' do
      allow(Onetime::Organization).to receive(:find_by_extid)
        .with('ext-org-123')
        .and_return(nil)

      logic.process_params
      expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
    end
  end

  # Instance-level exclusion (ORGS_AUDIT_LOGS_ENABLED). Default-true contract:
  # only an explicit false disables — an absent key (older config file) must
  # count as enabled. The check gates exposure only; SecretActivity collection
  # is out of scope here.
  describe 'instance feature flag' do
    def conf_with_audit_logs_flag(orgs_features)
      features = OT.conf.get('features', {}).merge('organizations' => orgs_features)
      OT.conf.merge('features' => features)
    end

    it 'rejects with forbidden before loading the org when the flag is false' do
      allow(OT).to receive(:conf)
        .and_return(OT::Config.wrap(conf_with_audit_logs_flag('audit_logs_enabled' => false)))

      logic.process_params
      expect { logic.raise_concerns }.to raise_error(Onetime::FormError) { |ex|
        expect(ex.error_type).to eq(:forbidden)
      }
      expect(Onetime::Organization).not_to have_received(:find_by_extid)
    end

    # The denial is an operator-visible security event: extid/actor must land
    # in OT.info's **payload (structured, filterable) rather than being
    # concatenated into the message string. Values are pinned, not `anything` —
    # `actor: anything` matches nil, so a regression that dropped the actor
    # would still pass while leaving the alert unattributable.
    it 'logs the denial with a structured payload' do
      allow(OT).to receive(:conf)
        .and_return(OT::Config.wrap(conf_with_audit_logs_flag('audit_logs_enabled' => false)))

      logic.process_params
      expect { logic.raise_concerns }.to raise_error(Onetime::FormError)

      expect(OT).to have_received(:info).with(
        a_string_including('audit_logs_enabled feature flag disabled'),
        hash_including(extid: 'ext-org-123', actor: 'cust-123'),
      )
    end

    # Parity with ConfigSerializer#build_feature_flags: a hand-edited config
    # can deliver the string 'false' where the shipped ERB emits a real
    # boolean. If only the serializer handled it, the UI would hide the tab
    # while this endpoint kept serving the trail.
    it "rejects when the flag is the string 'false' (hand-edited config)" do
      allow(OT).to receive(:conf)
        .and_return(OT::Config.wrap(conf_with_audit_logs_flag('audit_logs_enabled' => 'false')))

      logic.process_params
      expect { logic.raise_concerns }.to raise_error(Onetime::FormError) { |ex|
        expect(ex.error_type).to eq(:forbidden)
      }
      expect(Onetime::Organization).not_to have_received(:find_by_extid)
    end

    it "proceeds when the flag is the string 'true'" do
      allow(OT).to receive(:conf)
        .and_return(OT::Config.wrap(conf_with_audit_logs_flag('audit_logs_enabled' => 'true')))

      logic.process_params
      expect { logic.raise_concerns }.not_to raise_error
    end

    it 'counts nil as enabled (default-true contract)' do
      allow(OT).to receive(:conf)
        .and_return(OT::Config.wrap(conf_with_audit_logs_flag('audit_logs_enabled' => nil)))

      logic.process_params
      expect { logic.raise_concerns }.not_to raise_error
    end

    it 'proceeds when the flag is explicitly true' do
      allow(OT).to receive(:conf)
        .and_return(OT::Config.wrap(conf_with_audit_logs_flag('audit_logs_enabled' => true)))

      logic.process_params
      expect { logic.raise_concerns }.not_to raise_error
    end

    it 'counts an absent key as enabled (default-true contract)' do
      allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf_with_audit_logs_flag({})))

      logic.process_params
      expect { logic.raise_concerns }.not_to raise_error
    end
  end

  describe 'response shape' do
    def with_activity
      workspace = Onetime::Organization.new(display_name: 'Activity pagination')
      allow(Onetime::Organization).to receive(:find_by_extid).with(params['extid']).and_return(workspace)
      allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
        .with(workspace.objid, customer.objid).and_return(membership)
      workspace.record_secret_activity_event('created', at: 100, actor_id: actor_customer.objid)
      logic.process_params
      logic.raise_concerns
      yield workspace
    ensure
      [workspace.secret_activity_member, workspace.secret_activity_guest, workspace.secret_activity_detail,
       workspace.secret_activity_count, workspace.secret_activity_first_at].each(&:delete!)
    end

    it 'keeps the page total stable when an event arrives during actor lookup', :aggregate_failures do
      with_activity do |workspace|
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
          .with(workspace.objid, actor_customer.objid) do
            workspace.record_secret_activity_event('revealed', at: 200, partition: :guest)
            actor_membership
          end

        expect(logic.process).to include(records: [include('kind' => 'created')], total: 1)
        expect(workspace.secret_activity_events_page.map { |event| event['kind'] }).to eq(%w[revealed created])
      end
    end

    it 'counts both partitions even when the page covers only part of one' do
      params['limit'] = '1'
      with_activity do |workspace|
        workspace.record_secret_activity_event('expired', at: 200)
        workspace.record_secret_activity_event('revealed', at: 300, partition: :guest)

        expect(logic.process).to include(records: [include('kind' => 'revealed')], total: 3)
      end
    end

    it 'returns the page newest-first with count, total, and paging details' do
      logic.process_params
      logic.raise_concerns
      data = logic.process

      expect(data[:records]).to eq(sample_events)
      expect(data[:count]).to eq(2)
      expect(data[:total]).to eq(2)
      expect(data[:organization_id]).to eq('ext-org-123')
      expect(data[:user_id]).to eq('ext-cust-123')
      expect(data[:details]).to eq({
        offset: 0,
        limit: 50,
        actors: { 'cust-actor-789' => { 'email' => 'actor@example.com', 'extid' => 'ext-cust-actor-789' } },
        retention: {
          max_events: Onetime::Organization::Features::SecretActivity.max_events,
          max_guest_events: Onetime::Organization::Features::SecretActivity.max_guest_events,
          coalesce_window: Onetime::Organization::Features::SecretActivity.coalesce_window,
          trimmed: false,
        },
      })
    end
  end

  describe 'actor resolution' do
    before do
      logic.process_params
      logic.raise_concerns
    end

    it 'resolves active members to email + extid, keyed by full objid' do
      data = logic.process

      expect(data[:details][:actors]).to eq(
        'cust-actor-789' => { 'email' => 'actor@example.com', 'extid' => 'ext-cust-actor-789' },
      )
    end

    it 'omits removed/unknown actors so the UI renders the bare objid' do
      data = logic.process

      expect(data[:details][:actors]).not_to have_key('cust-gone-456')
    end

    it 'never mutates events — actor_id stays the raw full objid' do
      data = logic.process

      expect(data[:records].map { |ev| ev['actor_id'] }).to eq(%w[cust-actor-789 cust-gone-456])
      expect(data[:records].none? { |ev| ev.key?('email') }).to be(true)
    end

    it 'excludes actors whose membership is no longer active' do
      allow(actor_membership).to receive(:active?).and_return(false)

      data = logic.process

      expect(data[:details][:actors]).to eq({})
    end

    it 'skips an actor whose resolution raises instead of failing the page' do
      allow(actor_membership).to receive(:customer).and_raise(StandardError, 'redis hiccup')

      data = logic.process

      expect(data[:details][:actors]).to eq({})
      expect(OT).to have_received(:le).with(/actor resolution failed/, hash_including(actor_id: 'cust-actor-789'))
    end

    it 'leaves events without an actor_id out of the lookup entirely' do
      event = { 'kind' => 'expired', 'at' => 1_783_200_200.0, 'receipt' => 'rcpt3', 'secret' => 'scrt3' }
      allow(organization).to receive(:secret_activity_page_with_total).and_return([[event], 1])

      data = logic.process

      expect(data[:details][:actors]).to eq({})
    end
  end

  describe 'pagination input handling' do
    it 'passes through sane values' do
      logic = described_class.new(strategy_result, params.merge('offset' => '10', 'limit' => '25'))
      logic.process_params

      expect(logic.offset).to eq(10)
      expect(logic.limit).to eq(25)
    end

    it 'clamps hostile values server-side' do
      logic = described_class.new(strategy_result, params.merge('offset' => '-50', 'limit' => '99999'))
      logic.process_params

      expect(logic.offset).to eq(0)
      expect(logic.limit).to eq(200)
    end

    it 'floors a zero/garbage limit to 1' do
      logic = described_class.new(strategy_result, params.merge('limit' => '0'))
      logic.process_params

      expect(logic.limit).to eq(1)
    end
  end
end

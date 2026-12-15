# spec/integration/all/colonel_customer_support_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'securerandom'
require 'json'
require 'rack/test'

# Load the ColonelAPI application and its dependencies
# (apps/api is in the load path from spec_helper).
require 'colonel/application'

# Integration tests for the customer-support colonel features against real
# Redis (port 2163; type: :integration flushes after each example):
#
#   1. Customer search — ListUsers `search` param (bounded email-index HSCAN).
#   2. Billing read-out — GetUserDetails `details.billing` graceful degradation
#      (billing disabled / no Stripe identity / Stripe erroring / Stripe live).
#   3. Account suspend — SuspendUser/UnsuspendUser (audit + session revocation
#      + colonel privilege guard), login rejection (AuthenticateSession) and
#      session-auth rejection (BaseSessionAuthStrategy) for suspended accounts.
RSpec.describe 'Colonel customer support features', type: :integration do
  # Build the StrategyResult double Logic::Base expects (mirrors
  # entitlement_preview_spec.rb). The colonel is a REAL verified customer so
  # verify_one_of_roles!(colonel: true) exercises the actual policy.
  # `confirm_token` is where the colonel session auth strategy puts the
  # percent-decoded X-OTS-Confirm header (#4326) — never params. The gated verbs
  # exercised below refuse without it.
  def strategy_result_for(user, session: {}, confirm_token: nil)
    double(
      'StrategyResult',
      session: session,
      user: user,
      metadata: { ip: '127.0.0.1', confirm_token: confirm_token },
      auth_method: 'sessionauth',
    )
  end

  def create_customer(email:, role: 'customer', verified: 'true')
    cust          = Onetime::Customer.create!(email: email)
    cust.role     = role
    cust.verified = verified
    cust.verified_by = 'email' if verified.to_s == 'true'
    cust.save
    cust
  end

  let(:colonel) do
    create_customer(email: "colonel-#{SecureRandom.hex(4)}@example.com", role: 'colonel')
  end

  # ---------------------------------------------------------------------------
  # 1. Customer search (ListUsers `search` param)
  # ---------------------------------------------------------------------------
  describe 'ListUsers email search' do
    it 'returns only customers whose email contains the term (case-insensitive)' do
      alice = create_customer(email: 'alice-search@example.com')
      create_customer(email: 'bob-other@example.com')

      logic = ColonelAPI::Logic::Colonel::ListUsers.new(
        strategy_result_for(colonel), { 'search' => 'ALICE-SEARCH' },
      )
      logic.raise_concerns
      data = logic.process

      extids = data[:details][:users].map { |u| u[:extid] }
      expect(extids).to eq([alice.extid])
      expect(data[:details][:pagination][:total_count]).to eq(1)
      expect(data[:details][:pagination][:search]).to eq('ALICE-SEARCH')
    end

    it 'returns an empty page (not an error) when nothing matches' do
      create_customer(email: 'someone@example.com')

      logic = ColonelAPI::Logic::Colonel::ListUsers.new(
        strategy_result_for(colonel), { 'search' => 'no-such-account' },
      )
      logic.raise_concerns
      data = logic.process

      expect(data[:details][:users]).to eq([])
      expect(data[:details][:pagination][:total_count]).to eq(0)
    end

    it 'includes the suspended flag on list rows' do
      target = create_customer(email: 'suspended-row@example.com')
      Auth::Operations::Customers::SetSuspension.new(
        customer: target, suspended: true, actor: colonel.extid,
      ).call

      logic = ColonelAPI::Logic::Colonel::ListUsers.new(
        strategy_result_for(colonel), { 'search' => 'suspended-row' },
      )
      logic.raise_concerns
      data = logic.process

      expect(data[:details][:users].first[:suspended]).to be(true)
    end
  end

  # ---------------------------------------------------------------------------
  # 2. Billing on the customer page (GetUserDetails details.billing)
  # ---------------------------------------------------------------------------
  describe 'GetUserDetails billing read-out' do
    def user_details(target)
      logic = ColonelAPI::Logic::Colonel::GetUserDetails.new(
        strategy_result_for(colonel), { 'user_id' => target.extid },
      )
      logic.raise_concerns
      logic.process
    end

    let(:target) do
      cust        = create_customer(email: "billing-#{SecureRandom.hex(4)}@example.com")
      cust.planid = 'identity_plus_v1'
      cust.save
      cust
    end

    it 'degrades to plan-from-model when billing is not configured (test default)' do
      data    = user_details(target)
      billing = data[:details][:billing]

      expect(billing[:enabled]).to be(false)
      expect(billing[:plan_id]).to eq('identity_plus_v1')
      expect(billing[:stripe][:available]).to be(false)
      expect(billing[:stripe][:reason]).to eq('Billing is not configured')
      expect(billing[:stripe][:latest_invoice]).to be_nil
    end

    it 'degrades to "no Stripe customer linked" when enabled but no Stripe identity' do
      allow(Onetime.billing_config).to receive(:enabled?).and_return(true)
      stub_const('Stripe', Module.new)

      billing = user_details(target)[:details][:billing]

      expect(billing[:enabled]).to be(true)
      expect(billing[:plan_id]).to eq('identity_plus_v1')
      expect(billing[:stripe][:available]).to be(false)
      expect(billing[:stripe][:reason]).to eq('No Stripe customer linked')
    end

    context 'with a billing organization carrying Stripe identifiers' do
      let(:billing_org) do
        double(
          'Organization',
          extid: 'og_billing',
          display_name: 'Billing Org',
          planid: 'identity_plus_v1',
          subscription_status: 'active',
          subscription_period_end: '1700003600',
          stripe_customer_id: 'cus_test123',
          stripe_subscription_id: 'sub_test123',
          is_default: true,
        )
      end

      before do
        allow(Onetime.billing_config).to receive(:enabled?).and_return(true)
        allow(Onetime.billing_config).to receive(:stripe_key).and_return('sk_test_abc')
      end

      def stub_billing_org(logic)
        allow(logic).to receive(:billing_organization).and_return(billing_org)
        logic
      end

      def details_with_org(target)
        logic = ColonelAPI::Logic::Colonel::GetUserDetails.new(
          strategy_result_for(colonel), { 'user_id' => target.extid },
        )
        logic.raise_concerns
        stub_billing_org(logic)
        logic.process
      end

      it 'degrades (never 500s) when Stripe raises, keeping local plan data' do
        failing = Class.new do
          def self.retrieve(*) = raise(StandardError, 'stripe timeout')
          def self.list(*) = raise(StandardError, 'stripe timeout')
        end
        stub_const('Stripe', Module.new)
        stub_const('Stripe::Subscription', failing)
        stub_const('Stripe::Invoice', failing)

        billing = details_with_org(target)[:details][:billing]

        expect(billing[:stripe][:available]).to be(false)
        expect(billing[:stripe][:reason]).to include('stripe timeout')
        # Local data survives the Stripe outage.
        expect(billing[:plan_id]).to eq('identity_plus_v1')
        expect(billing[:organization][:subscription_status]).to eq('active')
        # The dashboard deep link still renders from the stored customer id.
        expect(billing[:stripe][:dashboard_url]).to eq(
          'https://dashboard.stripe.com/test/customers/cus_test123',
        )
      end

      it 'returns subscription + latest invoice + dashboard link when Stripe responds' do
        item         = double('Item', current_period_end: 1_700_003_600)
        subscription = double(
          'Subscription',
          id: 'sub_test123', status: 'active', items: double(data: [item]),
        )
        invoice = double(
          'Invoice',
          id: 'in_test1', number: 'INV-0001', status: 'paid', currency: 'usd',
          total: 3500, created: 1_700_000_000,
          hosted_invoice_url: 'https://invoice.stripe.com/i/in_test1',
        )
        sub_api = double('SubAPI')
        allow(sub_api).to receive(:retrieve).with('sub_test123').and_return(subscription)
        inv_api = double('InvAPI')
        allow(inv_api).to receive(:list)
          .with(customer: 'cus_test123', limit: 1)
          .and_return(double(data: [invoice]))

        stub_const('Stripe', Module.new)
        stub_const('Stripe::Subscription', sub_api)
        stub_const('Stripe::Invoice', inv_api)

        billing = details_with_org(target)[:details][:billing]

        expect(billing[:stripe][:available]).to be(true)
        expect(billing[:stripe][:subscription]).to eq(
          id: 'sub_test123', status: 'active', current_period_end: 1_700_003_600,
        )
        expect(billing[:stripe][:latest_invoice]).to include(
          number: 'INV-0001', status: 'paid', currency: 'usd', total: 3500,
        )
        expect(billing[:stripe][:dashboard_url]).to eq(
          'https://dashboard.stripe.com/test/customers/cus_test123',
        )
      end

      context 'when the stored Stripe customer id is not cus_-shaped' do
        let(:billing_org) do
          double(
            'Organization',
            extid: 'og_billing',
            display_name: 'Billing Org',
            planid: 'identity_plus_v1',
            subscription_status: 'active',
            subscription_period_end: '1700003600',
            # Starts with cus_ but carries URL/log metacharacters: the guard
            # must be a full-shape match, not a bare prefix check.
            stripe_customer_id: "cus_evil\n/../admin?x=1",
            stripe_subscription_id: '',
            is_default: true,
          )
        end

        it 'omits the dashboard deep link while the rest of the card renders' do
          stub_const('Stripe', Module.new)
          stub_const('Stripe::Invoice', double('InvAPI', list: double(data: [])))

          billing = details_with_org(target)[:details][:billing]

          expect(billing[:stripe][:available]).to be(true)
          expect(billing[:stripe][:customer_id]).to eq("cus_evil\n/../admin?x=1")
          expect(billing[:stripe][:dashboard_url]).to be_nil
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # 2a. Organization list (GetUserDetails details.organizations)
  #
  # Only default workspaces set Organization#is_default; an org created with
  # Organization.create! leaves it nil. The frontend schema requires a boolean,
  # so a nil here fails the whole customer page.
  # ---------------------------------------------------------------------------
  describe 'GetUserDetails organizations' do
    def user_details(target)
      logic = ColonelAPI::Logic::Colonel::GetUserDetails.new(
        strategy_result_for(colonel), { 'user_id' => target.extid },
      )
      logic.raise_concerns
      logic.process
    end

    let(:member) { create_customer(email: "orgs-#{SecureRandom.hex(4)}@example.com") }

    it 'reports is_default as false for an org that never set the field' do
      org = Onetime::Organization.create!("Team #{SecureRandom.hex(4)}", member)
      expect(org.is_default).to be_nil

      entry = user_details(member)[:details][:organizations].find { |o| o[:extid] == org.extid }

      expect(entry[:is_default]).to be(false)
    end

    it 'reports is_default as true for a default workspace' do
      org = Onetime::Organization.create!("Default #{SecureRandom.hex(4)}", member, nil, is_default: true)

      entry = user_details(member)[:details][:organizations].find { |o| o[:extid] == org.extid }

      expect(entry[:is_default]).to be(true)
    end

    # is_default marks the org OWNER's default workspace; is_customer_default
    # is this customer's own default (OrganizationLoader.default_organization).
    it "reports is_customer_default only on the customer's own default" do
      own = Onetime::Organization.create!("Own #{SecureRandom.hex(4)}", member, nil, is_default: true)
      admin   = create_customer(email: "admin-#{SecureRandom.hex(4)}@example.com")
      company = Onetime::Organization.create!("Company #{SecureRandom.hex(4)}", admin, nil, is_default: true)
      company.add_members_instance(member, through_attrs: { role: 'member' })

      entries = user_details(member)[:details][:organizations].to_h { |o| [o[:extid], o] }

      expect(entries[own.extid]).to include(is_default: true, is_customer_default: true)
      expect(entries[company.extid]).to include(is_default: true, is_customer_default: false)
    end

    it 'reports is_customer_default on the organization default_org_id names' do
      admin   = create_customer(email: "admin-#{SecureRandom.hex(4)}@example.com")
      company = Onetime::Organization.create!("Company #{SecureRandom.hex(4)}", admin)
      company.add_members_instance(member, through_attrs: { role: 'member' })
      member.default_org_id!(company.objid)

      entry = user_details(member)[:details][:organizations].find { |o| o[:extid] == company.extid }

      expect(entry[:is_customer_default]).to be(true)
    end

    # details.billing reads out the organization the customer OWNS and is
    # billed for. A joined organization carrying a Stripe customer, listed
    # with its owner's is_default flag, is not this customer's billing.
    it "reads billing from the customer's own workspace, not a joined paid organization" do
      own     = Onetime::Organization.create!("Own #{SecureRandom.hex(4)}", member, nil, is_default: true)
      admin   = create_customer(email: "admin-#{SecureRandom.hex(4)}@example.com")
      company = Onetime::Organization.create!("Company #{SecureRandom.hex(4)}", admin, nil, is_default: true)
      company.stripe_customer_id = "cus_#{SecureRandom.hex(6)}"
      company.planid             = 'team_plus_v1'
      company.save
      company.add_members_instance(member, through_attrs: { role: 'member' })

      billing = user_details(member)[:details][:billing]

      expect(billing[:plan_source]).to eq('organization')
      expect(billing[:organization][:extid]).to eq(own.extid)
      expect(billing[:organization][:planid]).not_to eq('team_plus_v1')
    end

    it 'labels the legacy customer plan when the customer owns no organization' do
      admin   = create_customer(email: "admin-#{SecureRandom.hex(4)}@example.com")
      company = Onetime::Organization.create!("Company #{SecureRandom.hex(4)}", admin, nil, is_default: true)
      company.add_members_instance(member, through_attrs: { role: 'member' })
      member.planid = 'identity'
      member.save

      billing = user_details(member)[:details][:billing]

      expect(billing).to include(plan_source: 'customer', plan_id: 'identity', organization: nil)
    end
  end

  # ---------------------------------------------------------------------------
  # 2b. Activity read-out (GetUserDetails details.secrets / details.receipts)
  #
  # These sections used to walk the entire `secret:*:object` and
  # `receipt:*:object` keyspaces, loading every object one at a time to filter
  # by owner — the 10k guard counted MATCHES, so it never tripped for a normal
  # user and the page timed out. They now read the per-owner indexes
  # (customer:<objid>:secrets / :receipts). What is asserted here is the
  # CONTRACT: the right items, count == items.size, an honest `truncated` flag,
  # and independent degradation.
  # ---------------------------------------------------------------------------
  describe 'GetUserDetails activity read-out' do
    # These examples persist REAL Secrets via spawn_pair: identifier
    # generation needs VERIFIABLE_ID_HMAC_SECRET and ciphertext= needs the
    # encryption keys, both provisioned by configure_familia during FULL
    # boot. An earlier spec's partial or failed boot can leave the process
    # without either (PR #3817 seed-60018 failure class), so guard-boot
    # like the sibling integration specs, and seed the env var for the
    # case where a partial boot already marked the state ready.
    before(:all) do
      ENV['VERIFIABLE_ID_HMAC_SECRET'] ||= SecureRandom.hex(32)
      begin
        OT.boot! :test unless OT.ready?
      rescue Redis::CannotConnectError, Redis::ConnectionError => e
        puts "SKIP: Requires Redis connection (#{e.class})"
        exit 0
      end
    end

    def user_details(target)
      logic = ColonelAPI::Logic::Colonel::GetUserDetails.new(
        strategy_result_for(colonel), { 'user_id' => target.extid },
      )
      logic.raise_concerns
      logic.process
    end

    let(:owner) { create_customer(email: "activity-#{SecureRandom.hex(4)}@example.com") }

    it 'lists only the owner\'s secrets, newest first, with count == items.size' do
      other = create_customer(email: "other-#{SecureRandom.hex(4)}@example.com")
      _r1, first  = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'mine one')
      _r2, second = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'mine two')
      Onetime::Receipt.spawn_pair(other.objid, 3600, 'not mine')

      secrets = user_details(owner)[:details][:secrets]

      expect(secrets[:items].map { |s| s[:secret_id] }).to eq([second.objid, first.objid])
      expect(secrets[:count]).to eq(secrets[:items].size)
      expect(secrets[:truncated]).to be(false)
    end

    it 'drops a destroyed secret from the list (index and counter move together)' do
      _r1, keep    = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'keep')
      _r2, destroy = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'destroy')
      destroy.destroy!

      secrets = user_details(owner)[:details][:secrets]

      expect(secrets[:items].map { |s| s[:secret_id] }).to eq([keep.objid])
      expect(secrets[:count]).to eq(1)
    end

    it 'reports an empty, non-truncated read-out for a customer with no activity' do
      details = user_details(owner)[:details]

      expect(details[:secrets]).to eq(count: 0, items: [], truncated: false)
      expect(details[:receipts]).to eq(count: 0, items: [], truncated: false)
    end

    it 'lists receipts off the per-customer index' do
      receipt, _secret = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'with receipt')
      owner.add_receipt(receipt)

      receipts = user_details(owner)[:details][:receipts]

      expect(receipts[:items].map { |r| r[:receipt_id] }).to eq([receipt.objid])
      expect(receipts[:count]).to eq(1)
      expect(receipts[:truncated]).to be(false)
    end

    it 'merges scanned pre-index secrets into an indexed page (mixed account)' do
      # PR #3914 P1 regression: an account straddling the index rollout has
      # BOTH indexed and pre-index secrets. The old guard ran the bounded
      # scan only when the index was completely empty, so pre-index secrets
      # were permanently invisible for mixed accounts, regardless of paging.
      _r1, pre_index = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'pre-index era')
      _r2, indexed   = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'indexed era')

      # Simulate the straddling shape: the older secret's object and the
      # shared counter exist, but the per-owner index never saw it.
      owner.secrets.remove_element(pre_index.objid)
      expect(owner.secrets.element_count).to eq(1)
      expect(owner.secrets_active.to_i).to eq(2)

      secrets = user_details(owner)[:details][:secrets]

      # The pre-index secret is surfaced, the doubly-found indexed secret is
      # deduped, and the union is newest first.
      expect(secrets[:items].map { |s| s[:secret_id] }).to eq([indexed.objid, pre_index.objid])
      expect(secrets[:count]).to eq(2)
      # The scan completed un-capped over the (small, test) keyspace, so the
      # union is everything that exists: the flag honestly reports complete.
      expect(secrets[:truncated]).to be(false)
    end

    it 'clears the incompleteness flag when a completed scan proves nothing live is missing' do
      # Counter says there are more secrets than the index holds (the mixed /
      # straddling-rollout shape), but the extra counted secrets no longer
      # exist anywhere (expired). Pre-merge this rendered a permanent
      # `truncated: true`; now the bounded scan goes and looks, and a scan
      # that ran to completion proves the indexed secret is all there is. (A
      # scan that hits its ROUNDS/DEADLINE caps still reports truncated.)
      Onetime::Receipt.spawn_pair(owner.objid, 3600, 'only indexed one')
      owner.secrets_active.reset(5)

      secrets = user_details(owner)[:details][:secrets]

      expect(secrets[:items].size).to eq(1)
      expect(secrets[:count]).to eq(1)
      expect(secrets[:truncated]).to be(false)
    end

    it 'scan fallback survives legacy String created values, newest first' do
      # The bounded-scan fallback runs only when the per-owner index is empty
      # while the secrets_active counter is positive (the pre-index account
      # shape). Legacy pre-JSON hash fields hydrate as raw Strings — Familia's
      # deserialize_value returns the value as-is when Oj's strict parse fails
      # — and String#-@ is the frozen-string operator, so the old
      # `-(row[:created] || 0)` sort raised ArgumentError on a mixed
      # Float/String batch, which degrade_on_error swallowed into an empty
      # secrets section.
      _r1, legacy = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'legacy value')
      _r2, modern = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'modern value')

      # Simulate pre-JSON-serialization data: write the raw hash field
      # directly. A Time#to_s-shaped value fails Oj strict parse and therefore
      # hydrates as a String (a bare numeric string would parse to a number).
      Onetime::Secret.dbclient.hset(legacy.dbkey, 'created', '2024-01-15 10:30:00 UTC')

      # Empty the index while the counter stays positive: exactly the state
      # that routes collect_secrets into scan_secrets_bounded.
      owner.secrets.delete!
      expect(owner.secrets.element_count).to eq(0)
      expect(owner.secrets_active.to_i).to be_positive

      secrets = user_details(owner)[:details][:secrets]

      # NOT the degraded `{items: [], truncated: true}` shape...
      expect(secrets[:items]).not_to be_empty
      expect(secrets[:truncated]).to be(false)
      # ...and newest first: the unparseable legacy timestamp coerces to a
      # tiny float, so it sorts as oldest.
      expect(secrets[:items].map { |s| s[:secret_id] }).to eq([modern.objid, legacy.objid])
      expect(secrets[:count]).to eq(2)
    end

    it 'still renders identity, plan and billing when the secrets read blows up' do
      logic = ColonelAPI::Logic::Colonel::GetUserDetails.new(
        strategy_result_for(colonel), { 'user_id' => owner.extid },
      )
      logic.raise_concerns
      allow(logic).to receive(:collect_secrets).and_raise(StandardError, 'datastore down')

      data = logic.process

      # The failing section degrades to empty-but-honest...
      expect(data[:details][:secrets]).to eq(count: 0, items: [], truncated: true)
      # ...and the rest of the record renders.
      expect(data[:record][:extid]).to eq(owner.extid)
      expect(data[:record][:email]).to eq(owner.email)
      expect(data[:details][:receipts][:truncated]).to be(false)
      expect(data[:details][:billing]).to include(:enabled, :plan_id)
    end
  end

  # Unit-level: merge_secret_sources is a pure function, so exercise the
  # truncated-propagation branches with synthetic rows instead of building
  # 100+ real secrets. The integration examples above cover the
  # truncated: false cases; these pin every way the flag must stay true.
  describe 'GetUserDetails#merge_secret_sources truncation contract' do
    let(:logic_class) { ColonelAPI::Logic::Colonel::GetUserDetails }
    let(:page_size)   { logic_class::INDEX_PAGE_SIZE }

    def merge(indexed, scanned)
      logic_class.allocate.send(:merge_secret_sources, indexed, scanned)
    end

    def rows(prefix, count, newest_first_from: count)
      Array.new(count) do |i|
        { secret_id: "#{prefix}#{i}", created: (newest_first_from - i).to_f }
      end
    end

    it 'keeps truncated when the scan hit its caps, even if the union fits a page' do
      result = merge(
        { items: rows('idx', 2), truncated: false },
        { items: rows('scan', 3), truncated: true },
      )

      expect(result[:truncated]).to be(true)
      expect(result[:items].size).to eq(5)
    end

    it 'keeps truncated when a further indexed page exists' do
      result = merge(
        { items: rows('idx', 2), truncated: true },
        { items: [], truncated: false },
      )

      expect(result[:truncated]).to be(true)
    end

    it 'sets truncated and slices newest-first when the deduped union overflows a page' do
      indexed = { items: rows('idx', page_size, newest_first_from: 500), truncated: false }
      scanned = { items: rows('scan', 10, newest_first_from: 1000), truncated: false }

      result = merge(indexed, scanned)

      expect(result[:truncated]).to be(true)
      expect(result[:items].size).to eq(page_size)
      # The 10 scanned rows are newest (created 1000..991), so they lead the page.
      expect(result[:items].first(10).map { |r| r[:secret_id] }).to eq(scanned[:items].map { |r| r[:secret_id] })
    end

    it 'dedupes scan re-finds by secret_id without inflating the union size' do
      shared = { secret_id: 'both', created: 5.0 }
      result = merge(
        { items: [shared], truncated: false },
        { items: [shared.dup, { secret_id: 'scan-only', created: 4.0 }], truncated: false },
      )

      expect(result[:items].map { |r| r[:secret_id] }).to eq(%w[both scan-only])
      expect(result[:truncated]).to be(false)
    end
  end

  # ---------------------------------------------------------------------------
  # 3. Account suspend
  # ---------------------------------------------------------------------------
  describe 'SuspendUser / UnsuspendUser' do
    let(:target) { create_customer(email: "target-#{SecureRandom.hex(4)}@example.com") }

    # SUSPEND is confirmation-gated (#4326) on the account email; UNSUSPEND is
    # the restorative arm and ignores the token.
    def run_logic(klass, params, confirm: target.email)
      logic = klass.new(strategy_result_for(colonel, confirm_token: confirm), params)
      logic.raise_concerns
      logic.process
    end

    it 'suspends, revokes the customer session, and writes one audit event' do
      db  = Familia.dbclient
      sid = SecureRandom.hex(32)
      db.set("session:#{sid}", JSON.generate(
        'authenticated' => true, 'external_id' => target.extid, 'email' => target.email,
      ))
      other_sid = SecureRandom.hex(32)
      db.set("session:#{other_sid}", JSON.generate(
        'authenticated' => true, 'external_id' => 'ur_someone_else',
      ))
      audit_before = Onetime::ColonelAuditEvent.count

      data = run_logic(
        ColonelAPI::Logic::Colonel::SuspendUser,
        { 'user_id' => target.extid, 'reason' => 'tos violation' },
      )

      expect(data[:record][:suspended]).to be(true)
      expect(data[:details][:changed]).to be(true)
      expect(data[:details][:sessions_revoked]).to eq(1)

      reloaded = Onetime::Customer.load(target.objid)
      expect(reloaded.suspended?).to be(true)
      expect(reloaded.suspended_reason).to eq('tos violation')
      expect(reloaded.suspended_by).to eq(colonel.extid)

      # The customer's session is gone; the unrelated one survives.
      expect(db.exists("session:#{sid}")).to eq(0)
      expect(db.exists("session:#{other_sid}")).to eq(1)

      # Exactly one audit event, from the op layer.
      expect(Onetime::ColonelAuditEvent.count).to eq(audit_before + 1)
      event = Onetime::ColonelAuditEvent.recent(1).first
      expect(event['verb']).to eq('customer.suspend')
      expect(event['target']).to eq(target.extid)
    end

    it 'unsuspends reversibly (data intact) and audits customer.unsuspend' do
      run_logic(ColonelAPI::Logic::Colonel::SuspendUser, { 'user_id' => target.extid })
      audit_before = Onetime::ColonelAuditEvent.count

      data = run_logic(ColonelAPI::Logic::Colonel::UnsuspendUser, { 'user_id' => target.extid })

      expect(data[:record][:suspended]).to be(false)
      reloaded = Onetime::Customer.load(target.objid)
      expect(reloaded.suspended?).to be(false)
      expect(reloaded.suspended_reason.to_s).to eq('')
      # Nothing destroyed: the account still exists with its email intact.
      expect(reloaded.email).to eq(target.email)

      expect(Onetime::ColonelAuditEvent.count).to eq(audit_before + 1)
      expect(Onetime::ColonelAuditEvent.recent(1).first['verb']).to eq('customer.unsuspend')
    end

    it 'refuses to suspend a colonel-role account (privilege guard)' do
      other_colonel = create_customer(
        email: "colonel2-#{SecureRandom.hex(4)}@example.com", role: 'colonel',
      )
      audit_before = Onetime::ColonelAuditEvent.count

      # The privilege guard is an INTERLOCK, so it runs AFTER the confirmation
      # gate (§0.2): a caller who has not named the target correctly must not
      # learn from a 422 that the account holds the colonel role.
      unconfirmed = ColonelAPI::Logic::Colonel::SuspendUser.new(
        strategy_result_for(colonel), { 'user_id' => other_colonel.extid },
      )
      expect { unconfirmed.raise_concerns }.to raise_error(Onetime::ConfirmationRequired)

      logic = ColonelAPI::Logic::Colonel::SuspendUser.new(
        strategy_result_for(colonel, confirm_token: other_colonel.email),
        { 'user_id' => other_colonel.extid },
      )
      expect { logic.raise_concerns }.to raise_error(OT::FormError, /cannot be suspended/i)

      expect(Onetime::Customer.load(other_colonel.objid).suspended?).to be(false)
      expect(Onetime::ColonelAuditEvent.count).to eq(audit_before)
    end

    it 'rejects non-colonel actors (defense-in-depth below the router role gate)' do
      staff = create_customer(email: "staff-#{SecureRandom.hex(4)}@example.com", role: 'staff')

      logic = ColonelAPI::Logic::Colonel::SuspendUser.new(
        strategy_result_for(staff), { 'user_id' => target.extid },
      )
      expect { logic.raise_concerns }.to raise_error(Onetime::Forbidden)
    end

    # #4337: idempotent in EFFECT, not in the trail. Re-suspending mutates
    # nothing and still reports changed=false, but the operator deliberately
    # reached for the suspend button on a named account and that attempt is
    # recorded — under the same verb, marked `outcome: 'no_change'`, so a
    # reviewer sees every attempt rather than only the ones that moved.
    # The count, or 'failed', is the operator's cue to suspend again; an
    # install without OAuth grants (simple mode, or no provider tables) has
    # nothing to report.
    it 'reports oauth_grants_revoked where the install has OAuth grants to revoke' do
      data = run_logic(ColonelAPI::Logic::Colonel::SuspendUser, { 'user_id' => target.extid })

      grants = Onetime.auth_config.full_enabled? && Auth::Database.connection.table_exists?(:oauth_grants)
      expect(data[:details].key?(:oauth_grants_revoked)).to be(grants)
    end

    it 'is idempotent in effect but still audits the attempt, reporting changed=false' do
      run_logic(ColonelAPI::Logic::Colonel::SuspendUser, { 'user_id' => target.extid })
      audit_before = Onetime::ColonelAuditEvent.count

      data = run_logic(ColonelAPI::Logic::Colonel::SuspendUser, { 'user_id' => target.extid })

      expect(data[:details][:changed]).to be(false)
      expect(Onetime::ColonelAuditEvent.count).to eq(audit_before + 1)

      event = Onetime::ColonelAuditEvent.recent(1).first
      expect(event['verb']).to eq('customer.suspend')
      expect(event['target']).to eq(target.extid)
      expect(event['detail']).to include('outcome' => 'no_change')
      # Nothing was destroyed or revoked, so the no-change write is fail-open.
      expect(Onetime::Customer.load(target.objid).suspended?).to be(true)
    end
  end

  describe 'suspension enforcement at the auth layer' do
    let(:password) { "correct-horse-#{SecureRandom.hex(4)}" }
    let(:target) do
      cust = create_customer(email: "auth-#{SecureRandom.hex(4)}@example.com")
      cust.update_passphrase!(password)
      cust
    end

    def suspend!(cust)
      Auth::Operations::Customers::SetSuspension.new(
        customer: cust, suspended: true, actor: colonel.extid,
      ).call
    end

    describe 'login (AuthenticateSession)' do
      def login_logic(email, pass)
        Core::Logic::Authentication::AuthenticateSession.new(
          strategy_result_for(nil, session: {}),
          { 'login' => email, 'password' => pass },
        )
      end

      it 'rejects a suspended customer even with valid credentials' do
        suspend!(target)

        logic = login_logic(target.email, password)
        logic.raise_concerns
        expect { logic.process }.to raise_error(OT::FormError, /suspended/i)
      end

      it 'accepts the same credentials once unsuspended (reversible)' do
        suspend!(target)
        Auth::Operations::Customers::SetSuspension.new(
          customer: Onetime::Customer.load(target.objid), suspended: false, actor: colonel.extid,
        ).call

        logic = login_logic(target.email, password)
        logic.raise_concerns
        expect { logic.process }.not_to raise_error
        expect(logic.greenlighted).to be(true)
      end
    end

    # V1 parses Basic auth itself (V1::ControllerBase#authorized) instead
    # of going through BasicAuthStrategy, and suspension does not rotate the
    # API token, so the V1 gate has to refuse a suspended account on its own.
    describe 'V1 API basic auth (V1::ControllerBase#authorized)' do
      include Rack::Test::Methods

      before(:all) do
        Onetime.boot! :test
        Onetime::Application::Registry.prepare_application_registry
      end

      # The memoized mount (Registry.rack_url_map), not a fresh
      # generate_rack_url_map per example, which would reset class-level
      # middleware state (registry.rb).
      def app
        Onetime::Application::Registry.rack_url_map
      end

      def v1_authcheck(cust, token, username: cust.email)
        basic_authorize(username, token)
        header 'Accept', 'application/json'
        get '/api/v1/authcheck'
        last_response
      end

      def v1_share(cust, token)
        basic_authorize(cust.email, token)
        header 'Accept', 'application/json'
        post '/api/v1/share', { 'secret' => 'suspended-share-probe' }
        last_response
      end

      # The refusal is the wrong-token answer, byte for byte: same status,
      # body and intended status, so a caller learns nothing more from it.
      def expect_wrong_token_answer(refused, wrong)
        expect(refused.status).to eq(wrong.status)
        expect(refused.body).to eq(wrong.body)
        expect(refused.headers['X-OTS-Intended-Status']).to eq('401')
        expect(wrong.headers['X-OTS-Intended-Status']).to eq('401')
      end

      it 'refuses a suspended account whose API token is still valid' do
        token = target.regenerate_apitoken
        expect(v1_authcheck(target, token).status).to eq(200)
        wrong = v1_authcheck(target, "#{token}-wrong")

        suspend!(Onetime::Customer.load(target.objid))

        expect_wrong_token_answer(v1_authcheck(target, token), wrong)
      end

      it 'refuses a suspended account that names itself by extid' do
        token = target.regenerate_apitoken
        expect(v1_authcheck(target, token, username: target.extid).status).to eq(200)
        wrong = v1_authcheck(target, "#{token}-wrong", username: target.extid)

        suspend!(Onetime::Customer.load(target.objid))

        expect_wrong_token_answer(v1_authcheck(target, token, username: target.extid), wrong)
      end

      it 'refuses a suspended account on a route that also allows anonymous callers' do
        token = target.regenerate_apitoken
        wrong = v1_share(target, "#{token}-wrong")

        suspend!(Onetime::Customer.load(target.objid))

        # Credentials are presented, so the route does not fall back to an
        # anonymous share: no secret is created for anyone.
        expect_wrong_token_answer(v1_share(target, token), wrong)
        expect(last_response.body).not_to include('secret_key')
      end

      it 'accepts the same API token again once unsuspended (reversible)' do
        token = target.regenerate_apitoken
        suspend!(Onetime::Customer.load(target.objid))
        Auth::Operations::Customers::SetSuspension.new(
          customer: Onetime::Customer.load(target.objid), suspended: false, actor: colonel.extid,
        ).call

        expect(v1_authcheck(target, token).status).to eq(200)
      end
    end

    describe 'session authentication (BaseSessionAuthStrategy)' do
      let(:strategy) { Onetime::Application::AuthStrategies::SessionAuthStrategy.new }

      def env_for(cust)
        {
          'rack.session' => {
            'authenticated' => true,
            # #4409: hand-seeded sessions need the surface marker the login hooks record.
            Onetime::Session::Surface::KEY => Onetime::Session::Surface::CANONICAL,
            'external_id' => cust.extid,
            # Full mode refuses a signed-in session without the Rodauth account id its login records.
            'account_id' => 1,
            'email' => cust.email,
          },
          'onetime.domain_strategy' => :canonical,
        }
      end

      it 'rejects every request from a suspended customer' do
        suspend!(target)

        result = strategy.authenticate(env_for(target), nil)

        expect(result).to be_a(Otto::Security::Authentication::AuthFailure)
        expect(result.failure_reason).to include('ACCOUNT_SUSPENDED')
      end

      it 'authenticates the same session again once unsuspended' do
        suspend!(target)
        Auth::Operations::Customers::SetSuspension.new(
          customer: Onetime::Customer.load(target.objid), suspended: false, actor: colonel.extid,
        ).call

        result = strategy.authenticate(env_for(target), nil)

        expect(result).not_to be_a(Otto::Security::Authentication::AuthFailure)
        expect(result.user.objid).to eq(target.objid)
      end
    end
  end
end

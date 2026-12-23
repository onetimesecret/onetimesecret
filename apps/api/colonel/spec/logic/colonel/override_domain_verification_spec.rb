# apps/api/colonel/spec/logic/colonel/override_domain_verification_spec.rb
#
# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'securerandom'
require 'colonel/logic'
require 'onetime/operations/verify_domain'

RSpec.describe ColonelAPI::Logic::Colonel::OverrideDomainVerification do
  let(:colonel) do
    instance_double(Onetime::Customer,
      objid: 'cust_colonel', extid: 'ur_colonel', role: 'colonel',
      account_verified?: true, mailbox_verified?: true, anonymous?: false)
  end

  # This verb bypasses DNS proof of ownership, so it requires the domain name in
  # X-OTS-Confirm (#4326, TIER 2). `confirm_token` is where the colonel session
  # auth strategy puts the percent-decoded header — never params.
  def strategy_result_for(confirm_token = 'secrets.example.com')
    double('StrategyResult', session: {}, user: colonel,
      auth_method: 'sessionauth', metadata: { confirm_token: confirm_token })
  end

  let(:strategy_result) { strategy_result_for }

  # Mutable stand-in for Onetime::CustomDomain so mutation (or the absence
  # of mutation) is directly observable without a datastore. The stored
  # fields are covered at the end of this file, with real records.
  let(:domain_class) do
    Class.new do
      attr_accessor :verified, :resolving, :updated, :verified_by_override
      attr_reader :saved_fields

      def initialize(verified:, resolving:)
        @verified  = verified
        @resolving = resolving
        @updated   = 0
      end

      def save_fields(*names)
        @saved_fields = names
        self
      end

      def refresh! = self

      def domainid = 'cd_internal'
      def extid = 'cd_target'
      def display_domain = 'secrets.example.com'
      def verification_state = @verified ? :verified : :unverified
      def ready? = !!(@verified && @resolving)
    end
  end

  let(:custom_domain) { domain_class.new(verified: false, resolving: false) }

  def logic_for(params = {})
    described_class.new(strategy_result, { 'extid' => 'cd_target' }.merge(params))
  end

  def run(params = {})
    logic = logic_for(params)
    logic.raise_concerns
    logic.process
  end

  before do
    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(OT).to receive(:li)
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(custom_domain)
    allow(Onetime::ColonelAuditEvent).to receive(:record)
  end

  # ---- Server-side confirmation (#4326) --------------------------------------

  describe 'confirmation' do
    let(:expected_confirm_token) { 'secrets.example.com' }

    def confirmed_logic_for(confirm_token)
      described_class.new(
        strategy_result_for(confirm_token),
        { 'extid' => 'cd_target', 'verified' => 'true' },
      )
    end

    it_behaves_like 'a confirmed colonel action'

    it 'does not accept the extid the URL already carried' do
      expect { confirmed_logic_for('cd_target').raise_concerns }
        .to raise_error(Onetime::ConfirmationRequired)
    end
  end

  # The marker is what makes the override survive the next VerifyDomain run
  # (refresh job, customer/colonel/CLI verify) when the TXT check fails.
  describe 'verified_by_override marker' do
    it 'sets the marker when verified is overridden to true' do
      data = run('verified' => 'true')

      expect(custom_domain.verified_by_override).to be(true)
      expect(data[:record]).to include(verified: true, verified_by_override: true)
    end

    it 'clears the marker when verified is overridden to false' do
      held = domain_class.new(verified: true, resolving: true)
      held.verified_by_override = true
      allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(held)

      run('verified' => 'false')

      expect(held.verified_by_override).to be(false)
    end

    it 'leaves the marker alone when only resolving is overridden' do
      run('resolving' => 'true')

      expect(custom_domain.verified_by_override).to be_nil
    end
  end

  describe 'the fields written' do
    {
      { 'verified' => 'true' } => [:verified, :verified_by_override, :updated],
      { 'resolving' => 'false' } => [:resolving, :updated],
      { 'verified' => 'false', 'resolving' => 'true' } => [:verified, :verified_by_override, :resolving, :updated],
    }.each do |params, fields|
      it "are #{fields.join(', ')} for #{params}" do
        run(params)

        expect(custom_domain.saved_fields).to eq(fields)
      end
    end
  end

  describe 'success_data change indicators' do
    it 'reports both flags changed when overrides flip them' do
      data = run('verified' => 'true', 'resolving' => 'true')

      expect(data[:details]).to include(
        previous_verified: false,
        previous_resolving: false,
        current_verified: true,
        current_resolving: true,
        verified_changed: true,
        resolving_changed: true,
      )
      expect(custom_domain.verified).to be(true)
      expect(custom_domain.resolving).to be(true)
    end

    it 'reports no change for a no-op override and an omitted flag' do
      already_verified = domain_class.new(verified: true, resolving: false)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(already_verified)

      data = run('verified' => 'true')

      expect(data[:details]).to include(
        previous_verified: true,
        current_verified: true,
        verified_changed: false,
        previous_resolving: false,
        current_resolving: false,
        resolving_changed: false,
      )
      expect(already_verified.resolving).to be(false)
    end

    it 'reports a change when clearing a previously-set flag' do
      was_verified = domain_class.new(verified: true, resolving: true)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(was_verified)

      data = run('verified' => 'false')

      expect(data[:details]).to include(
        previous_verified: true,
        current_verified: false,
        verified_changed: true,
        resolving_changed: false,
      )
      expect(was_verified.verified).to be(false)
      expect(was_verified.resolving).to be(true)
    end
  end

  describe 'boolean param parsing' do
    %w[true 1 yes on TRUE Yes].each do |spelling|
      it "parses #{spelling.inspect} as true" do
        expect(logic_for('verified' => spelling).verified_param).to be(true)
      end
    end

    %w[false 0 no off FALSE No].each do |spelling|
      it "parses #{spelling.inspect} as false" do
        expect(logic_for('verified' => spelling).verified_param).to be(false)
      end
    end

    it 'treats a blank param as nil (unchanged) when the other flag is set' do
      logic = logic_for('verified' => 'true', 'resolving' => '   ')

      expect(logic.verified_param).to be(true)
      expect(logic.resolving_param).to be_nil
    end

    it 'rejects an unrecognized value without touching the domain' do
      expect { logic_for('verified' => 'maybe') }
        .to raise_error(Onetime::FormError, /Invalid boolean value for verified: "maybe"/)

      expect(Onetime::CustomDomain).not_to have_received(:find_by_extid)
      expect(custom_domain.verified).to be(false)
      expect(custom_domain.resolving).to be(false)
    end

    it 'rejects an unrecognized resolving value naming the resolving field' do
      expect { logic_for('resolving' => 'sometimes') }
        .to raise_error(Onetime::FormError, /Invalid boolean value for resolving/)
    end

    it 'requires at least one flag when both params are absent or blank' do
      expect { logic_for('verified' => '', 'resolving' => nil) }
        .to raise_error(Onetime::FormError, /At least one of verified or resolving/)
    end
  end

  # A domain check (Operations::VerifyDomain) that stores its result between
  # this request's read of the record and its write. Only the flags the
  # operator named are written, so the rest of that result stays.
  describe 'a check that finishes during the request', :datastore do
    let(:suffix) { SecureRandom.hex(4) }
    let(:org) { Onetime::Organization.new(display_name: "Override #{suffix}").tap(&:save) }
    let(:custom_domain) { Onetime::CustomDomain.create!("override-#{suffix}.com", org.objid) }
    let(:strategy_result) { strategy_result_for(custom_domain.display_domain) }

    after do
      stored&.destroy!
      org.destroy! if org.exists?
    end

    def stored
      Onetime::CustomDomain.find_by_identifier(custom_domain.identifier)
    end

    def store(**fields)
      stored.tap { |copy| fields.each { |name, value| copy.public_send(:"#{name}=", value) } }.save
    end

    def check(validated)
      strategy = instance_double(
        Onetime::DomainValidation::BaseStrategy,
        validate_ownership: { validated: validated, message: 'TXT lookup', data: { 'txt' => validated } },
        check_status: { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } },
        proves_ownership?: true,
      )
      Onetime::Operations::VerifyDomain.new(domain: stored, strategy: strategy).call
    end

    def override(params, during:)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(stored)
      logic = logic_for(params)
      logic.raise_concerns
      check(during)
      logic.process
    end

    def flags
      record = stored
      [record.ownership_verified == true, record.verified_by_override == true, record.resolving == true]
    end

    it 'keeps a failed lookup when only resolving is overridden' do
      store(ownership_verified: true, resolving: true)
      override({ 'resolving' => 'false' }, during: false)

      expect(flags).to eq([false, false, false])
    end

    # The answer and the audit log give the state as it is stored after the
    # write, not as the request read it.
    it 'answers and audits the result of that check', :aggregate_failures do
      store(ownership_verified: true, resolving: true)
      data = override({ 'resolving' => 'true' }, during: false)

      expect(data[:record]).to include(verified: false, resolving: true, verification_state: 'resolving')
      expect(data[:details]).to include(previous_verified: true, current_verified: false)
      expect(Onetime::ColonelAuditEvent).to have_received(:record)
        .with(hash_including(detail: hash_including(new_verified: '(unchanged)', current_state: 'resolving')))
    end

    # The override is stored by then: it must not go without its audit event.
    it 'is audited and answered when the record cannot be read again after the write', :aggregate_failures do
      copy = stored
      allow(copy).to receive(:refresh!).and_raise(Redis::CannotConnectError)
      allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(copy)
      logic = logic_for('verified' => 'true')
      logic.raise_concerns

      expect(logic.process[:record]).to include(verified: true, verified_by_override: true)
      expect(flags).to eq([true, true, false])
      expect(Onetime::ColonelAuditEvent).to have_received(:record)
        .with(hash_including(result: :success, detail: hash_including(new_verified: true)))
    end

    it 'keeps a passed lookup when only resolving is overridden', :aggregate_failures do
      override({ 'resolving' => 'false' }, during: true)

      expect(flags).to eq([true, false, false])
      expect(stored.verified_confirmed_at.to_i).to be_positive
    end

    it 'keeps the virtual host and the confirmation when verified is overridden to true', :aggregate_failures do
      override({ 'verified' => 'true' }, during: true)

      expect(flags).to eq([true, true, true])
      expect([stored.parse_vhost['status'], stored.verified_confirmed_at.to_i.positive?]).to eq(['ACTIVE_SSL', true])
    end

    it 'withdraws the verification of a check that passed when verified is overridden to false' do
      override({ 'verified' => 'false' }, during: true)

      expect(flags).to eq([false, false, true])
    end

    it 'answers as not found, and stores nothing, for a domain removed during the request', :aggregate_failures do
      logic = logic_for('verified' => 'true')
      allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(stored)
      logic.raise_concerns
      stored.destroy!

      expect { logic.process }.to raise_error(Onetime::RecordNotFound)
      expect([stored, Onetime::CustomDomain.dbclient.exists(custom_domain.dbkey)]).to eq([nil, 0])
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
    end
  end
end

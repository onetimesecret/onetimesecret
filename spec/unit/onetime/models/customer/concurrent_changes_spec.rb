# spec/unit/onetime/models/customer/concurrent_changes_spec.rb
#
# frozen_string_literal: true

# A process that changes a customer works on a copy it loaded earlier. What
# another process stores in the meantime (a suspension, a new password, an API
# key) has to stay: each writer stores the fields it changed and no others.
#
# Real datastore: the question is what the record holds afterwards.
#
# Run: tests/lanes/run unit --only spec/unit/onetime/models/customer/concurrent_changes_spec.rb
require 'spec_helper'
require_relative '../../../../../apps/web/core/logic/authentication'
require 'auth/operations/customers/doctor'
require 'auth/operations/customers/set_suspension'
require 'auth/operations/customers/set_role'
require 'auth/operations/customers/set_plan'
require 'auth/operations/set_customer_verification'
require 'auth/operations/join_domain_organization'

RSpec.describe Onetime::Customer, 'changes stored since a copy was loaded', :datastore do
  let(:old_password) { 'Old-Password-1234!' }
  let(:new_password) { 'New-Password-5678!' }

  before do
    @record             = described_class.create!(email: "concurrent_#{SecureRandom.hex(8)}@onetimesecret.com")
    @record.update_passphrase(old_password)
    @record.verified    = true
    @record.verified_by = 'email'
    @record.save
    @copy               = stored
  end

  after { (stored || @record).destroy! }

  def stored = described_class.load(@record.objid)

  # What another process does with its own copy.
  def change_elsewhere
    other                  = stored
    other.update_passphrase!(new_password)
    other.suspended        = true
    other.suspended_reason = 'abuse'
    other.apitoken         = 'new-api-key'
    other.save_fields(:suspended, :suspended_reason, :apitoken)
  end

  def expect_changes_kept
    expect(stored).to have_attributes(suspended?: true, suspended_reason: 'abuse', apitoken: 'new-api-key')
    expect(stored.passphrase?(new_password)).to be(true)
    expect(stored.passphrase?(old_password)).to be(false)
  end

  describe '#persist_fields!' do
    it 'stores the named field and the updated stamp, and nothing else', :aggregate_failures do
      change_elsewhere
      @copy.locale = 'fr'
      @copy.planid = 'not-named'

      expect(@copy.persist_fields!(:locale)).to be(true)
      expect_changes_kept
      expect(stored).to have_attributes(locale: 'fr', updated: be_within(0.01).of(@copy.updated))
      expect(stored.planid).not_to eq('not-named')
    end

    it 'does not store a removed record again', :aggregate_failures do
      stored.destroy!

      expect { @copy.persist_fields!(:locale) }.to raise_error(Onetime::RecordNotFound)
      expect(described_class.exists?(@record.objid)).to be(false)
      expect(described_class.instances.member?(@record.objid)).to be(false)
    end

    {
      'before the write of the fields' => ->(copy, remove) do
        copy.define_singleton_method(:save_fields) { |*names, **options| remove.call && super(*names, **options) }
      end,
      'right after the write of the fields' => ->(copy, remove) do
        copy.define_singleton_method(:save_fields) { |*names, **options| super(*names, **options).tap { remove.call } }
      end,
    }.each do |moment, interleave|
      it "leaves nothing of a record that is removed #{moment}", :aggregate_failures do
        interleave.call(@copy, -> { stored.destroy! || true })

        expect { @copy.persist_fields!(:locale, :role) }.to raise_error(Onetime::RecordNotFound)
        expect(described_class.exists?(@record.objid)).to be(false)
        expect(described_class.instances.member?(@record.objid)).to be(false)
        expect(described_class.extid_lookup[@record.extid]).to be_nil
        expect(described_class.objid_lookup[@record.objid]).to be_nil
        expect(described_class.role_index_for('customer').member?(@record.objid)).to be(false)
      end
    end

    it 'keeps the address of a new account when the old record is removed during the write' do
      successor = nil
      record    = -> { stored.destroy! }
      address   = @record.email
      @copy.define_singleton_method(:save_fields) do |*names, **options|
        record.call
        successor = Onetime::Customer.create!(email: address)
        super(*names, **options)
      end

      expect { @copy.persist_fields!(:locale) }.to raise_error(Onetime::RecordNotFound)
      expect(described_class.find_by_email(address)&.objid).to eq(successor.objid)
    ensure
      successor&.destroy!
    end

    # A sign-up whose second write failed leaves a record without it.
    it 'adds a missing lookup by extid' do
      described_class.extid_lookup.remove_field(@record.extid)
      @copy.persist_fields!(:locale)

      expect(described_class.find_by_extid(@record.extid)&.objid).to eq(@record.objid)
    end

    it 'refuses an anonymous customer' do
      expect { described_class.new(role: 'anonymous').persist_fields!(:locale) }
        .to raise_error(Onetime::Problem, /Anonymous/)
    end

    it 'moves the customer to the index of the new role', :aggregate_failures do
      @copy.role = 'colonel'
      @copy.persist_fields!(:role)

      expect(described_class.role_index_for('colonel').member?(@record.objid)).to be(true)
      expect(described_class.role_index_for('customer').member?(@record.objid)).to be(false)
    end

    it 'leaves the index of the stored role alone when the role is not named', :aggregate_failures do
      stored.tap { |other| other.role = 'colonel' }.persist_fields!(:role)
      @copy.persist_fields!(:locale)

      expect(stored.role).to eq('colonel')
      expect(described_class.role_index_for('customer').member?(@record.objid)).to be(false)
    end

    it 'drops the membership snapshot of a changed default organization' do
      allow(Onetime::MembershipSnapshot).to receive(:forget)
      @copy.default_org_id = 'another-org'
      @copy.persist_fields!(:default_org_id)

      expect(Onetime::MembershipSnapshot).to have_received(:forget).with(@copy)
    end
  end

  describe 'a password sign-in' do
    let(:session) { {} }
    let(:strategy_result) do
      double('StrategyResult', session: session, user: nil, metadata: { ip: '127.0.0.1' }, authenticated?: false, auth_method: 'noauth')
    end

    # The change is stored after the password check and before the sign-in
    # writes the customer.
    def sign_in(&change)
      allow(Onetime::Session::Rotation).to receive(:rotate!) do
        change.call
        nil
      end
      logic = Core::Logic::Authentication::AuthenticateSession.new(
        strategy_result, { 'login' => @record.email, 'password' => old_password }, 'en'
      )
      logic.raise_concerns
      logic.process
    end

    it 'keeps a suspension, a new password and a new API key', :aggregate_failures do
      sign_in { change_elsewhere }

      expect_changes_kept
      expect(session['external_id']).to eq(@record.extid)
    end

    it 'signs nobody in to an account that was removed', :aggregate_failures do
      expect { sign_in { stored.destroy! } }.to raise_error(Onetime::RecordNotFound)

      expect(session).not_to include('external_id', 'authenticated')
      expect(described_class.exists?(@record.objid)).to be(false)
    end
  end

  describe '#upgrade_passphrase_hash!' do
    before do
      @record.passphrase            = BCrypt::Password.create(old_password, cost: 4).to_s
      @record.passphrase_encryption = '1'
      @record.save
      @copy                         = stored
    end

    it 'stores the same password under the current algorithm', :aggregate_failures do
      expect(@copy.upgrade_passphrase_hash!(old_password)).to be(true)
      expect(stored).to have_attributes(passphrase: @copy.passphrase, passphrase_encryption: '2')
      expect(stored.argon2_hash?(stored.passphrase)).to be(true)
      expect(stored.passphrase?(old_password)).to be(true)
    end

    it 'upgrades a hash that is stored as a bare string', :aggregate_failures do
      @record.dbclient.hset(@record.dbkey, 'passphrase', @record.passphrase)

      expect(stored.upgrade_passphrase_hash!(old_password)).to be(true)
      expect(stored.passphrase?(old_password)).to be(true)
      expect(stored.passphrase_encryption).to eq('2')
    end

    it 'keeps a password that was set before the upgrade', :aggregate_failures do
      change_elsewhere

      expect(@copy.upgrade_passphrase_hash!(old_password)).to be(false)
      expect_changes_kept
    end

    it 'keeps a password that is set while the hash is computed', :aggregate_failures do
      allow(@copy).to receive(:hash_passphrase).and_wrap_original do |original, value|
        change_elsewhere
        original.call(value)
      end

      expect(@copy.upgrade_passphrase_hash!(old_password)).to be(false)
      expect_changes_kept
    end
  end

  # Each block changes the customer with the copy loaded before the change. The
  # attributes are what it has to have stored.
  {
    'a role change' => [
      ->(copy) { Auth::Operations::Customers::SetRole.new(customer: copy, role: 'admin', actor: 'cli').call },
      { role: 'admin' },
    ],
    'a plan change' => [
      ->(copy) { Auth::Operations::Customers::SetPlan.new(customer: copy, planid: 'identity', actor: 'cli').call },
      { planid: 'identity' },
    ],
    'a verification change' => [
      ->(copy) { Auth::Operations::SetCustomerVerification.new(customer: copy, verified: false, verified_by: nil).call },
      { account_verified?: false, verified_by: nil },
    ],
    'a recorded provisioning failure' => [
      ->(copy) { copy.mark_provisioning_failed!(code: 'workspace_collision', classification: 'phantom_index', at: 5.0) },
      {
        provisioning_failure_code: 'workspace_collision',
        provisioning_failure_classification: 'phantom_index',
        provisioning_failed_at: 5.0,
      },
    ],
  }.each do |name, (change, attributes)|
    it "are kept by #{name}, which is stored too", :aggregate_failures do
      change_elsewhere
      change.call(@copy)

      expect_changes_kept
      expect(stored).to have_attributes(attributes)
    end
  end

  it 'are kept by a cleared provisioning failure, which is stored too', :aggregate_failures do
    @record.mark_provisioning_failed!(code: 'workspace_collision', classification: 'phantom_index')
    copy = stored
    change_elsewhere
    copy.clear_provisioning_failure!

    expect_changes_kept
    expect(stored).to have_attributes(
      provisioning_failure_code: nil, provisioning_failure_classification: nil, provisioning_failed_at: nil,
    )
  end

  describe 'a repair by the customers doctor' do
    def repair(check)
      doctor = Auth::Operations::Customers::Doctor.new(customer: @copy, repair: true)
      allow(doctor).to receive(:repairing?).and_return(true)
      doctor.send(check, [], [])
    end

    it 'clears a default workspace that is gone', :aggregate_failures do
      stored.tap { |other| other.default_org_id = 'gone' }.persist_fields!(:default_org_id)
      @copy                                     = stored
      change_elsewhere
      repair(:check_orphan_default_org)

      expect_changes_kept
      expect(stored.default_org_id).to be_nil
    end

    it 'records a missing provenance', :aggregate_failures do
      stored.tap { |other| other.verified_by = nil }.persist_fields!(:verified_by)
      @copy                                  = stored
      change_elsewhere
      repair(:check_verified_consistency)

      expect_changes_kept
      expect(stored.verified_by).to eq('legacy')
    end
  end

  it 'are kept by a suspension and its end', :aggregate_failures do
    stored.update_passphrase!(new_password)
    result = Auth::Operations::Customers::SetSuspension.new(customer: @copy, suspended: true, actor: 'cli').call

    expect(result.status).to eq(:success)
    expect(stored.suspended?).to be(true)
    expect(stored.passphrase?(new_password)).to be(true)

    copy = stored
    stored.update_passphrase!('Third-Password-9012!')
    Auth::Operations::Customers::SetSuspension.new(customer: copy, suspended: false, actor: 'cli').call

    expect(stored).to have_attributes(suspended?: false, suspended_reason: nil, suspended_by: nil)
    expect(stored.passphrase?('Third-Password-9012!')).to be(true)
  end

  it 'are kept by an SSO sign-in that moves the default workspace', :aggregate_failures do
    personal = Onetime::Organization.create!('Personal', @record, is_default: true)
    domain   = Onetime::Organization.create!('Domain', @record)
    join     = Auth::Operations::JoinDomainOrganization.allocate
    join.instance_variable_set(:@customer, @copy)
    change_elsewhere

    expect(join.send(:adopt_domain_default_org, domain)).to include(adopted: true)
    expect_changes_kept
    expect(stored.default_org_id).to eq(domain.objid)
  ensure
    [personal, domain].compact.each(&:destroy!)
  end
end

# apps/web/auth/spec/operations/teardown_account_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'auth/operations/teardown_account'

RSpec.describe Auth::Operations::TeardownAccount do
  let(:customer) do
    double('Customer', extid: 'ur_target', custid: 'target@example.com', mark_closure_started!: nil)
  end
  let(:customer_deleter) { instance_double(Auth::Operations::DestroyCustomerRecord, call: true) }
  let(:admin_revoker) { instance_double(Onetime::Operations::Sessions::RevokeAllForCustomer, call: nil) }
  let(:self_revoker) do
    instance_double(Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent, call: nil)
  end

  before do
    allow(Auth::Operations::DestroyCustomerRecord).to receive(:new).and_return(customer_deleter)
    allow(Onetime::Operations::Sessions::RevokeAllForCustomer).to receive(:new).and_return(admin_revoker)
    allow(Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent)
      .to receive(:new).and_return(self_revoker)
    allow(Auth::Operations::RemoveAuthenticationData).to receive(:call)
      .and_return(success: true, account_id: 42)
  end

  it 'permanently deletes a simple-mode self-service account without Colonel audit operations' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(false)

    expect(self_revoker).to receive(:call).ordered
    expect(customer_deleter).to receive(:call).ordered.and_return(true)

    result = described_class.new(customer: customer).call

    expect(result.status).to eq(:success)
    expect(Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent)
      .to have_received(:new).with(customer: customer, except_session_id: nil)
    expect(Onetime::Operations::Sessions::RevokeAllForCustomer).not_to have_received(:new)
    expect(Auth::Operations::RemoveAuthenticationData).not_to have_received(:call)
  end

  # The marker is what keeps `customers sync-auth-accounts` from provisioning
  # a new auth account for a record whose closure stalled after the SQL
  # identity was deleted (#4819); the closed accounts row used to do that.
  it 'marks the customer as closing just before it closes the auth account' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)

    expect(self_revoker).to receive(:call).ordered
    expect(customer).to receive(:mark_closure_started!).ordered
    expect(Auth::Operations::RemoveAuthenticationData).to receive(:call).ordered
      .and_return(success: true, account_id: 42)
    expect(customer_deleter).to receive(:call).ordered.and_return(true)

    expect(described_class.new(customer: customer).call.status).to eq(:success)
  end

  # Simple mode has no auth account: the sign-in lives on the record, so the
  # record deletion is the step the marker precedes.
  it 'marks a simple-mode customer just before it deletes the record' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(false)

    expect(self_revoker).to receive(:call).ordered
    expect(customer).to receive(:mark_closure_started!).ordered
    expect(customer_deleter).to receive(:call).ordered.and_return(true)

    expect(described_class.new(customer: customer).call.status).to eq(:success)
  end

  it 'leaves the customer unmarked when the first mutation is refused' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)

    result = described_class.new(customer: customer, before_mutation: ->(_stage) { false }).call

    expect(result.status).to eq(:refused)
    expect(customer).not_to have_received(:mark_closure_started!)
    expect(self_revoker).not_to have_received(:call)
  end

  # Sessions are gone but the account is intact and the customer signs in
  # again: a marker here would report a live account as an interrupted
  # closure, and a later switch to full mode would leave it without one.
  it 'leaves a live account unmarked when revalidation stops it after session revocation' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)
    guard = lambda { |stage| stage == :session_revocation }

    result = described_class.new(customer: customer, actor: 'ur_colonel', before_mutation: guard).call

    expect(result.blocked_stage).to eq(:authentication_closure)
    expect(customer).not_to have_received(:mark_closure_started!)
  end

  it 'leaves a live simple-mode account unmarked when revalidation stops it before the record deletion' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(false)
    guard = lambda { |stage| stage != :customer_deletion }

    result = described_class.new(customer: customer, actor: 'ur_colonel', before_mutation: guard).call

    expect(result.blocked_stage).to eq(:customer_deletion)
    expect(customer).not_to have_received(:mark_closure_started!)
  end

  it 'leaves the customer unmarked when session revocation raises' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)
    allow(admin_revoker).to receive(:call).and_raise(RuntimeError, 'valkey unavailable')

    expect { described_class.new(customer: customer, actor: 'ur_colonel').call }
      .to raise_error(RuntimeError, 'valkey unavailable')
    expect(customer).not_to have_received(:mark_closure_started!)
  end

  it 'revokes sessions, closes SQL credentials, then deletes Redis state for an admin purge' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)

    expect(admin_revoker).to receive(:call).ordered
    expect(Auth::Operations::RemoveAuthenticationData).to receive(:call)
      .with(
        extid: 'ur_target',
        db: nil,
        allow_missing: true,
        revoke_sessions: false,
        retain_account: false,
      ).ordered
      .and_return(success: true, account_id: 42)
    expect(customer_deleter).to receive(:call).ordered.and_return(true)

    result = described_class.new(customer: customer, actor: 'ur_colonel', reason: 'request').call

    expect(result.status).to eq(:success)
    expect(result.account_id).to eq(42)
    expect(Onetime::Operations::Sessions::RevokeAllForCustomer).to have_received(:new).with(
      customer: customer,
      actor: 'ur_colonel',
      reason: 'request',
      bulk_audit_context: nil,
      sweep_untracked: true,
      self_service: false,
    )
  end

  it 'passes a declined untracked-session sweep through to the administrative revocation' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(false)

    result = described_class.new(
      customer: customer,
      actor: 'cli',
      reason: 'bulk',
      sweep_untracked_sessions: false,
    ).call

    expect(result.status).to eq(:success)
    expect(Onetime::Operations::Sessions::RevokeAllForCustomer).to have_received(:new).with(
      customer: customer,
      actor: 'cli',
      reason: 'bulk',
      bulk_audit_context: nil,
      sweep_untracked: false,
      self_service: false,
    )
  end

  # A user-triggered close-account routes the nested administrative revoke to
  # the security trail, not the count-capped operator trail.
  it 'threads self_service: through to the administrative revocation' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(false)

    described_class.new(customer: customer, actor: 'ur_self', self_service: true).call

    expect(Onetime::Operations::Sessions::RevokeAllForCustomer).to have_received(:new)
      .with(hash_including(self_service: true))
  end

  it 'revalidates immediately before each administrative mutation' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)
    stages = []
    guard  = lambda do |stage|
      stages << stage
      true
    end

    result = described_class.new(
      customer: customer,
      actor: 'ur_colonel',
      before_mutation: guard,
    ).call

    expect(result.status).to eq(:success)
    expect(stages).to eq([:session_revocation, :authentication_closure, :customer_deletion])
    expect(result.completed_stages)
      .to eq([:session_revocation, :authentication_closure, :customer_deletion])
  end

  it 'returns a truthful partial result when revalidation blocks after session revocation' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)
    guard = lambda { |stage| stage == :session_revocation }

    result = described_class.new(
      customer: customer,
      actor: 'ur_colonel',
      before_mutation: guard,
    ).call

    expect(result.status).to eq(:partial)
    expect(result.blocked_stage).to eq(:authentication_closure)
    expect(result.completed_stages).to eq([:session_revocation])
    expect(Auth::Operations::RemoveAuthenticationData).not_to have_received(:call)
    expect(customer_deleter).not_to have_received(:call)
  end

  it 'uses the Rodauth transaction database for self-service teardown' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)
    account = { id: 42, external_id: 'ur_target' }
    db      = double('Auth database')
    allow(Onetime::Customer).to receive(:find_by_extid).with('ur_target').and_return(customer)

    result = described_class.new(account: account, db: db, retain_auth_account: true).call

    expect(result.status).to eq(:success)
    expect(result.account_id).to eq(42)
    expect(Auth::Operations::RemoveAuthenticationData).to have_received(:call).with(
      extid: 'ur_target',
      db: db,
      allow_missing: true,
      revoke_sessions: false,
      retain_account: true,
    )
    expect(Auth::Operations::DestroyCustomerRecord).to have_received(:new).with(customer: customer)
  end

  it 'scrubs SQL credentials when the account has no resolvable Redis customer' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)
    account = { id: 42, external_id: 'ur_missing', email: 'missing@example.com' }
    db      = double('Auth database')
    allow(Onetime::Customer).to receive(:find_by_extid).with('ur_missing').and_return(nil)
    allow(Onetime::Customer).to receive(:find_by_email).with('missing@example.com').and_return(nil)

    result = described_class.new(account: account, db: db).call

    expect(result.status).to eq(:success)
    expect(Auth::Operations::RemoveAuthenticationData).to have_received(:call).with(
      extid: 'ur_missing',
      db: db,
      allow_missing: true,
      revoke_sessions: false,
      retain_account: false,
    )
    expect(customer_deleter).not_to have_received(:call)
  end

  it 'does not delete Redis state when closing SQL credentials fails' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)
    allow(Auth::Operations::RemoveAuthenticationData).to receive(:call)
      .and_return(success: false, error: 'database unavailable')

    expect { described_class.new(customer: customer).call }
      .to raise_error(Onetime::Problem, /database unavailable/)

    expect(customer_deleter).not_to have_received(:call)
  end

  # The after_close_account hook runs inside Rodauth's close_account
  # transaction, which inserts the "Account closed" audit row after the hook
  # and deletes the row itself last, so only that caller leaves the row and
  # its audit log behind. Everywhere else, admin purge and the simple-mode
  # delete endpoint included, the row and its audit log go here (#4819).
  it 'deletes the SQL identity and its audit log outright unless Rodauth owns the last step' do
    allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true)

    described_class.new(customer: customer, actor: 'ur_colonel', reason: 'request').call
    described_class.new(customer: customer, self_service: true).call
    expect(Auth::Operations::RemoveAuthenticationData).to have_received(:call)
      .with(hash_including(retain_account: false)).twice

    described_class.new(customer: customer, self_service: true, retain_auth_account: true).call
    expect(Auth::Operations::RemoveAuthenticationData).to have_received(:call)
      .with(hash_including(retain_account: true)).once
  end

  # Customers::ExpireUnverified passes VERIFIED: an owner can follow the
  # verification link while the removal is under way (review finding
  # G04-V1-1). The sign-in stays, so the record stays and is not left
  # marked as closing.
  describe 'keep_auth_status:' do
    before { allow(Onetime.auth_config).to receive(:full_enabled?).and_return(true) }

    it 'is passed on only when given' do
      described_class.new(customer: customer, self_service: true).call
      expect(Auth::Operations::RemoveAuthenticationData).to have_received(:call)
        .with(hash_excluding(:keep_status))

      described_class.new(customer: customer, self_service: true, keep_auth_status: 2).call
      expect(Auth::Operations::RemoveAuthenticationData).to have_received(:call)
        .with(hash_including(keep_status: 2))
    end

    it 'stops before the record when the auth account is kept, and clears the marker it wrote' do
      allow(customer).to receive(:mark_closure_started!).and_return(:written)
      allow(customer).to receive(:clear_closure_marker!)
      allow(Auth::Operations::RemoveAuthenticationData).to receive(:call)
        .and_return(success: false, kept: true, account_id: 42, error: 'kept')

      result = described_class.new(customer: customer, self_service: true, keep_auth_status: 2).call

      expect(result.status).to eq(:partial)
      expect(result.blocked_stage).to eq(:authentication_closure)
      expect(result.completed_stages).to eq([:session_revocation])
      expect(customer).to have_received(:clear_closure_marker!)
      expect(customer_deleter).not_to have_received(:call)
    end

    it 'leaves a marker an earlier closure wrote' do
      allow(customer).to receive(:mark_closure_started!).and_return(:kept)
      allow(customer).to receive(:clear_closure_marker!)
      allow(Auth::Operations::RemoveAuthenticationData).to receive(:call)
        .and_return(success: false, kept: true, account_id: 42, error: 'kept')

      described_class.new(customer: customer, self_service: true, keep_auth_status: 2).call

      expect(customer).not_to have_received(:clear_closure_marker!)
      expect(customer_deleter).not_to have_received(:call)
    end

    it 'does not report success for a kept account that has no customer record' do
      account = { id: 42, external_id: 'ur_missing', email: 'missing@example.com' }
      allow(Onetime::Customer).to receive(:find_by_extid).with('ur_missing').and_return(nil)
      allow(Onetime::Customer).to receive(:find_by_email).with('missing@example.com').and_return(nil)
      allow(Auth::Operations::RemoveAuthenticationData).to receive(:call)
        .and_return(success: false, kept: true, account_id: 42, error: 'kept')

      result = described_class.new(account: account, db: double('Auth database'), keep_auth_status: 2).call

      expect(result.status).to eq(:refused)
      expect(result.blocked_stage).to eq(:authentication_closure)
      expect(result.account_id).to eq(42)
    end

    it 'does not make the record deletion conditional in full mode, where the row went first' do
      described_class.new(customer: customer, self_service: true, keep_auth_status: 2).call

      expect(Auth::Operations::DestroyCustomerRecord).to have_received(:new).with(customer: customer)
    end
  end

  # In simple mode the record is the account, so its own flag is what a
  # verification changes (review finding G04-V1-4).
  describe 'keep_auth_status: in simple mode' do
    before do
      allow(Onetime.auth_config).to receive(:full_enabled?).and_return(false)
      allow(customer).to receive(:clear_closure_marker!)
    end

    it 'makes the record deletion conditional only when Verified is the status to keep' do
      described_class.new(customer: customer, self_service: true).call
      expect(Auth::Operations::DestroyCustomerRecord).to have_received(:new).with(customer: customer)

      described_class.new(customer: customer, self_service: true, keep_auth_status: 2).call
      expect(Auth::Operations::DestroyCustomerRecord).to have_received(:new)
        .with(customer: customer, unless_verified: true)
    end

    it 'reports a kept record as blocked and clears the marker it wrote' do
      allow(customer).to receive(:mark_closure_started!).and_return(:written)
      allow(customer_deleter).to receive(:call).and_return(false)

      result = described_class.new(customer: customer, self_service: true, keep_auth_status: 2).call

      expect(result.status).to eq(:partial)
      expect(result.blocked_stage).to eq(:customer_deletion)
      expect(result.completed_stages).to eq([:session_revocation])
      expect(customer).to have_received(:clear_closure_marker!)
    end

    it 'leaves a marker an earlier closure wrote' do
      allow(customer).to receive(:mark_closure_started!).and_return(:kept)
      allow(customer_deleter).to receive(:call).and_return(false)

      described_class.new(customer: customer, self_service: true, keep_auth_status: 2).call

      expect(customer).not_to have_received(:clear_closure_marker!)
    end

    it 'leaves the marker alone when the record was deleted' do
      allow(customer).to receive(:mark_closure_started!).and_return(:written)

      result = described_class.new(customer: customer, self_service: true, keep_auth_status: 2).call

      expect(result.status).to eq(:success)
      expect(customer).not_to have_received(:clear_closure_marker!)
    end
  end
end

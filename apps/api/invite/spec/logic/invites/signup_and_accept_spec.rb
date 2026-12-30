# apps/api/invite/spec/logic/invites/signup_and_accept_spec.rb
#
# frozen_string_literal: true

# SignupAndAccept Endpoint Specification
#
# POST /api/invite/:token/signup
#
# This endpoint handles organization invite signups. It:
# - Validates invite token (must be pending, not expired)
# - Derives email from token (email not user-provided)
# - Validates the password BEFORE any account-existence check (#3856)
# - Checks if account already exists in authdb or Redis -> generic
#   signup_unavailable error that does not confirm account existence
# - Creates account + customer + default workspace
# - Accepts the invitation (adds user to organization)
# - Auto-logins the user
# - Returns success
#
# Run: pnpm run test:rspec apps/api/invite/spec/logic/invites/signup_and_accept_spec.rb

require_relative '../../spec_helper'

RSpec.describe InviteAPI::Logic::Invites::SignupAndAccept do
  let(:organization) do
    build_mock_organization(
      objid: 'org-test-123',
      extid: 'org-ext-test-123',
      display_name: 'Test Organization'
    )
  end

  let(:invited_email) { 'newuser@example.com' }
  let(:normalized_email) { 'newuser@example.com' }
  let(:invite_token) { SecureRandom.hex(24) }

  let(:invitation) do
    inv = build_mock_invitation(
      objid: 'inv-test-123',
      token: invite_token,
      invited_email: invited_email,
      role: 'member',
      organization: organization,
      organization_objid: 'org-test-123',
      'pending?' => true,
      'expired?' => false
    )
    allow(inv).to receive(:joined_at).and_return(Time.now.to_i)
    inv
  end

  let(:valid_password) { 'SecureP@ssw0rd123!' }
  let(:weak_password) { '123' }

  let(:session) do
    options = session_options
    {}.tap { |data| data.define_singleton_method(:options) { options } }
  end
  let(:session_options) { {} }
  let(:client_ip) { '192.168.1.100' }

  # The canonical host with sign-in on, which is where the link in the
  # invitation email opens. The endpoint answers 404 on a host that is not
  # known to offer sign-in, and metadata without a domain_strategy describes
  # such a host. The lookup is the one a request on this host resolves to, so
  # the host policy reads nothing from the datastore.
  let(:strategy_result) do
    build_strategy_result(
      session: session,
      user: nil,          # Not authenticated - this is signup
      authenticated: false,
      metadata: {
        ip: client_ip,
        domain_strategy: :canonical,
        display_domain: 'onetimesecret.com',
        custom_domain_lookup: Onetime::CustomDomain::Lookup.absent('onetimesecret.com'),
      }
    )
  end

  let(:valid_params) do
    {
      'token' => invite_token,
      'password' => valid_password
    }
  end

  let(:mock_auth_db) do
    # Mock Sequel dataset for accounts table
    accounts_ds = double('accounts_dataset')
    allow(accounts_ds).to receive(:where).and_return(accounts_ds)
    allow(accounts_ds).to receive(:any?).and_return(false)
    allow(accounts_ds).to receive(:first).and_return({ id: 123, email: normalized_email })
    allow(accounts_ds).to receive(:update)

    db = double('Auth::Database.connection')
    allow(db).to receive(:[]).with(:accounts).and_return(accounts_ds)
    db
  end

  # Source uses auth_logger (Onetime.get_logger('Auth')) for its semantic logs,
  # not the OT.info shim. Stub the Auth logger so .debug/.info/.error during
  # the spec don't fail the test, and so individual examples can set focused
  # expectations on it.
  let(:auth_logger_double) do
    instance_double(SemanticLogger::Logger, info: nil, debug: nil, warn: nil, error: nil)
  end

  before do
    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(OT).to receive(:le)
    allow(OT::Utils).to receive(:normalize_email).and_return(normalized_email)
    allow(OT::Utils).to receive(:obscure_email).and_return('ne***@example.com')
    allow(Auth::Database).to receive(:connection).and_return(mock_auth_db)
    allow(Onetime).to receive(:get_logger).with('Auth').and_return(auth_logger_double)
    allow(Onetime::CustomDomain::SigninConfig).to receive(:global_signin_enabled).and_return(true)
  end

  describe '#process_params' do
    subject(:logic) { described_class.new(strategy_result, valid_params) }

    it 'extracts and sanitizes token from params' do
      expect(logic.instance_variable_get(:@token)).to eq(invite_token)
    end

    it 'extracts password from params' do
      expect(logic.instance_variable_get(:@password)).to eq(valid_password)
    end
  end

  describe '#raise_concerns' do
    let(:rate_limiter) { instance_double(Onetime::Security::InviteTokenRateLimiter) }

    before do
      allow(Onetime::Security::InviteTokenRateLimiter).to receive(:new)
        .with(client_ip)
        .and_return(rate_limiter)
      allow(rate_limiter).to receive(:check!)
      allow(rate_limiter).to receive(:record_attempt)
    end

    context 'with valid pending invitation' do
      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(invitation)
        allow(Onetime::Customer).to receive(:email_exists?)
          .with(normalized_email)
          .and_return(false)
      end

      subject(:logic) { described_class.new(strategy_result, valid_params) }

      it 'does not raise any error' do
        expect { logic.raise_concerns }.not_to raise_error
      end

      it 'derives email from invitation token, not from user input' do
        logic.raise_concerns
        expect(logic.instance_variable_get(:@email)).to eq(normalized_email)
      end
    end

    context 'when token is missing' do
      let(:params_without_token) { valid_params.merge('token' => '') }

      subject(:logic) { described_class.new(strategy_result, params_without_token) }

      it 'raises form error for missing token' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError, /Token is required/)
      end
    end

    context 'when password is missing' do
      let(:params_without_password) { valid_params.merge('password' => '') }

      subject(:logic) { described_class.new(strategy_result, params_without_password) }

      it 'raises form error for missing password' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError, /Password is required/)
      end
    end

    context 'when token is invalid/not found' do
      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(nil)
      end

      subject(:logic) { described_class.new(strategy_result, valid_params) }

      it 'raises not found error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
      end
    end

    context 'when invitation is expired' do
      let(:expired_invitation) do
        build_mock_invitation(
          token: invite_token,
          invited_email: invited_email,
          organization: organization,
          'pending?' => true,
          'expired?' => true
        )
      end

      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(expired_invitation)
      end

      subject(:logic) { described_class.new(strategy_result, valid_params) }

      it 'raises form error for expired invitation' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError, /expired/i)
      end
    end

    context 'when invitation is already accepted' do
      let(:accepted_invitation) do
        build_mock_invitation(
          token: invite_token,
          invited_email: invited_email,
          organization: organization,
          status: 'active',
          'pending?' => false,
          'active?' => true,
          'expired?' => false
        )
      end

      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(accepted_invitation)
      end

      subject(:logic) { described_class.new(strategy_result, valid_params) }

      it 'raises form error for already accepted invitation' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError, /already been/)
      end
    end

    context 'when organization no longer exists' do
      let(:orphaned_invitation) do
        build_mock_invitation(
          token: invite_token,
          invited_email: invited_email,
          organization: nil,
          'pending?' => true,
          'expired?' => false
        )
      end

      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(orphaned_invitation)
      end

      subject(:logic) { described_class.new(strategy_result, valid_params) }

      it 'raises form error for missing organization' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError, /Organization no longer exists/)
      end
    end

    # Anti-enumeration posture (#3856): when the invited email already has an
    # account, the response must be generic — same message and error_type for
    # both stores, no account_exists signal, no assertion that an account
    # exists. See raise_signup_unavailable in the logic class.
    context 'when account already exists in authdb' do
      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(invitation)

        # Simulate account exists in authdb
        accounts_ds = double('accounts_dataset')
        allow(accounts_ds).to receive(:where).and_return(accounts_ds)
        allow(accounts_ds).to receive(:any?).and_return(true)
        allow(mock_auth_db).to receive(:[]).with(:accounts).and_return(accounts_ds)
      end

      subject(:logic) { described_class.new(strategy_result, valid_params) }

      it 'raises the generic signup_unavailable error without confirming account existence' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |err|
          expect(err.message).to eq(described_class::SIGNUP_UNAVAILABLE_MESSAGE)
          expect(err.error_type).to eq('signup_unavailable')
          expect(err.field).to be_nil
          expect(err.message).not_to match(/already exists/i)
        end
      end
    end

    context 'when account already exists in Redis (Customer)' do
      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(invitation)
        allow(Onetime::Customer).to receive(:email_exists?)
          .with(normalized_email)
          .and_return(true)
      end

      subject(:logic) { described_class.new(strategy_result, valid_params) }

      it 'raises the generic signup_unavailable error without confirming account existence' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |err|
          expect(err.message).to eq(described_class::SIGNUP_UNAVAILABLE_MESSAGE)
          expect(err.error_type).to eq('signup_unavailable')
          expect(err.field).to be_nil
        end
      end
    end

    # Regression for #3856: the two existence stores must be indistinguishable
    # from each other, and an invalid-password probe must be indistinguishable
    # across "account exists" and "no account".
    context 'enumeration hardening (#3856)' do
      subject(:logic) { described_class.new(strategy_result, valid_params) }

      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(invitation)
      end

      def capture_form_error(logic_instance)
        logic_instance.raise_concerns
        nil
      rescue Onetime::FormError => ex
        ex
      end

      def stub_authdb_exists(exists)
        accounts_ds = double('accounts_dataset')
        allow(accounts_ds).to receive(:where).and_return(accounts_ds)
        allow(accounts_ds).to receive(:any?).and_return(exists)
        allow(mock_auth_db).to receive(:[]).with(:accounts).and_return(accounts_ds)
      end

      it 'returns an identical error payload whether the account lives in authdb or Redis' do
        stub_authdb_exists(true)
        authdb_error = capture_form_error(described_class.new(strategy_result, valid_params))

        stub_authdb_exists(false)
        allow(Onetime::Customer).to receive(:email_exists?)
          .with(normalized_email)
          .and_return(true)
        redis_error = capture_form_error(described_class.new(strategy_result, valid_params))

        expect(authdb_error).not_to be_nil
        expect(redis_error).not_to be_nil
        expect(authdb_error.to_h).to eq(redis_error.to_h)
      end

      it 'never uses the account_exists error_type' do
        stub_authdb_exists(true)
        err = capture_form_error(described_class.new(strategy_result, valid_params))

        expect(err.error_type).not_to eq('account_exists')
      end

      it 'returns the identical password error whether or not the account exists' do
        weak_params = valid_params.merge('password' => weak_password)

        # Account exists: the password check must fire first, so the probe
        # learns nothing from the existence branch.
        stub_authdb_exists(true)
        exists_error = capture_form_error(described_class.new(strategy_result, weak_params))

        # No account anywhere:
        stub_authdb_exists(false)
        allow(Onetime::Customer).to receive(:email_exists?)
          .with(normalized_email)
          .and_return(false)
        fresh_error = capture_form_error(described_class.new(strategy_result, weak_params))

        expect(exists_error).not_to be_nil
        expect(fresh_error).not_to be_nil
        expect(exists_error.error_type).to eq('password_too_short')
        expect(exists_error.to_h).to eq(fresh_error.to_h)
      end
    end

    context 'when password does not meet minimum length' do
      let(:params_with_weak_password) { valid_params.merge('password' => weak_password) }

      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(invitation)
        allow(Onetime::Customer).to receive(:email_exists?)
          .with(normalized_email)
          .and_return(false)
      end

      subject(:logic) { described_class.new(strategy_result, params_with_weak_password) }

      it 'raises form error for weak password' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError, /at least 8 characters/i)
      end
    end

    context 'when rate limited' do
      before do
        allow(rate_limiter).to receive(:check!)
          .and_raise(Onetime::LimitExceeded.new('Too many requests'))
      end

      subject(:logic) { described_class.new(strategy_result, valid_params) }

      it 'raises rate limit error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::LimitExceeded)
      end
    end
  end

  # NOTE: The historical "#process" describe block tested an obsolete contract
  # where this logic class directly invoked Auth::Operations::EnsureCustomerForAccount /
  # EnsureDefaultWorkspace and accepted the invitation itself. The current source (#3221)
  # delegates Customer/workspace creation to Rodauth's after_create_account
  # hook (apps/web/auth/config/hooks/account.rb) and reserves invitation
  # acceptance for a separate explicit /accept call. The current contract is
  # covered by "#process invitation reload after signup" below; see also the
  # success_data block.

  # The session minted here is hand-written (no request-scoped Rodauth login
  # runs), so the surface marker (#4409) must be stamped from the strategy
  # metadata or the fail-closed gate refuses the invitee's next request — the
  # frontend's POST /accept.
  describe '#setup_session' do
    let(:customer) do
      build_mock_customer(extid: 'ext-invitee', email: normalized_email, role: 'customer', locale: 'en')
    end

    def logic_for(metadata)
      result = build_strategy_result(session: session, user: nil, authenticated: false, metadata: metadata)
      logic  = described_class.new(result, valid_params)
      logic.instance_variable_set(:@customer, customer)
      logic.instance_variable_set(:@invitation, invitation)
      logic.instance_variable_set(:@token, invite_token)
      allow(Familia).to receive(:dbclient).and_return(double('dbclient', del: 1))
      logic
    end

    it 'stamps the canonical surface from the strategy metadata' do
      logic = logic_for(ip: client_ip, domain_strategy: :canonical, display_domain: 'onetimesecret.com')
      logic.send(:setup_session, 123, { id: 123, external_id: 'ext-invitee' })

      expect(session['authenticated']).to be(true)
      expect(session[Onetime::Session::Surface::KEY]).to eq(Onetime::Session::Surface::CANONICAL)
    end

    it 'stamps a custom surface keyed by the custom-domain identifier' do
      logic = logic_for(
        ip: client_ip,
        domain_strategy: :custom,
        display_domain: 'secrets.tenant.example',
        custom_domain_id: 'cd_abc123',
      )
      logic.send(:setup_session, 123, { id: 123, external_id: 'ext-invitee' })

      expect(session[Onetime::Session::Surface::KEY]).to eq({ 'kind' => 'custom', 'id' => 'cd_abc123' })
    end

    it 'stamps nil (fail closed) when the metadata carries no resolvable surface' do
      logic = logic_for(ip: client_ip)
      logic.send(:setup_session, 123, { id: 123, external_id: 'ext-invitee' })

      expect(session).to have_key(Onetime::Session::Surface::KEY)
      expect(session[Onetime::Session::Surface::KEY]).to be_nil
    end
  end

  describe '#success_data' do
    let(:new_customer) do
      build_mock_customer(
        extid: 'ext-123',
        email: invited_email
      )
    end

    subject(:logic) { described_class.new(strategy_result, valid_params) }

    before do
      logic.instance_variable_set(:@customer, new_customer)
      logic.instance_variable_set(:@invitation, invitation)
    end

    it 'returns record wrapper with user_id' do
      data = logic.success_data
      expect(data[:record][:user_id]).to eq('ext-123')
    end

    it 'returns organization details' do
      data = logic.success_data
      expect(data[:record][:organization][:id]).to eq(organization.extid)
      expect(data[:record][:organization][:display_name]).to eq('Test Organization')
    end

    it 'returns role from invitation' do
      data = logic.success_data
      expect(data[:record][:role]).to eq('member')
    end

    it 'returns the invitation status (pending until the explicit /accept call)' do
      allow(invitation).to receive(:status).and_return('pending')
      data = logic.success_data
      expect(data[:record][:invitation_status]).to eq('pending')
    end

    it 'includes auto_login flag' do
      data = logic.success_data
      expect(data[:record][:auto_login]).to be true
    end
  end

  # GH #3221 — the after_create_account hook leaves the invitation in pending
  # state. SignupAndAccept reloads via find_by_token (still valid post-signup)
  # and asserts the invitation has NOT been accepted yet — the frontend
  # completes the join via an explicit POST /api/invite/:token/accept against
  # the session this endpoint just established.
  describe '#process invitation reload after signup' do
    let(:new_customer) do
      cust = build_mock_customer(
        objid: 'cust-new-123',
        custid: 'cust-new-123',
        extid: 'ext-new-123',
        email: invited_email,
        obscure_email: 'ne***@example.com'
      )
      allow(cust).to receive(:role).and_return('customer')
      allow(cust).to receive(:locale).and_return('en')
      cust
    end

    let(:rate_limiter) { instance_double(Onetime::Security::InviteTokenRateLimiter) }

    let(:account_row) { { id: 123, email: normalized_email, external_id: 'ext-new-123' } }

    # Sequel dataset double for accounts table operations. Exposed as a let
    # so individual contexts can override .first to exercise error branches
    # (e.g. account row missing after create_account).
    let(:accounts_ds) do
      ds = double('accounts_ds')
      allow(ds).to receive(:where).and_return(ds)
      allow(ds).to receive(:first).and_return(account_row)
      allow(ds).to receive(:any?).and_return(false)
      allow(ds).to receive(:update)
      ds
    end

    before do
      allow(Onetime::Security::InviteTokenRateLimiter).to receive(:new)
        .with(client_ip)
        .and_return(rate_limiter)
      allow(rate_limiter).to receive(:check!)
      allow(rate_limiter).to receive(:record_attempt)

      # raise_concerns and post-signup reload both go through find_by_token.
      allow(Onetime::OrganizationMembership).to receive(:find_by_token)
        .with(invite_token)
        .and_return(invitation)
      allow(Onetime::Customer).to receive(:email_exists?)
        .with(normalized_email)
        .and_return(false)

      # Rodauth create_account returns nil on success. The real hook chain
      # (apps/web/auth/config/hooks/account.rb) creates the customer and
      # auto-verifies the SQL account but does NOT call accept! — the
      # invitation stays pending. We model that here.
      allow(Auth::Config).to receive(:create_account).and_return(nil)

      # setup_session now establishes a real Rodauth login-session via
      # internal_request_eval (#4391) so the active_session_id_hmac join key is
      # stamped and the account_active_session_keys row is inserted. That path
      # needs the authdb and a booted auth app, neither of which this unit spec
      # has, so stub the seam and return a representative Rodauth session hash.
      # Keys mirror the real thing: session_key ('account_id') is a string, the
      # active_sessions/base defaults are symbols (no Roda sessions plugin on the
      # auth router). setup_session stringifies them on merge.
      allow(Auth::Config).to receive(:internal_request_eval).and_return(
        'account_id' => 123,
        :active_session_id => 'raw-active-session-id',
        'active_session_id_hmac' => 'stamped-join-key',
        :authenticated_by => ['password']
      )

      allow(Auth::Database).to receive(:connection).and_return(double(:[] => accounts_ds))

      allow(Onetime::Customer).to receive(:find_by_extid)
        .with('ext-new-123')
        .and_return(new_customer)

      allow(Auth::Logging).to receive(:log_auth_event)
      allow(Familia).to receive(:now).and_return(double(to_i: Time.now.to_i, to_f: Time.now.to_f))
      allow(Familia).to receive(:dbclient).and_return(double(del: true))
    end

    subject(:logic) { described_class.new(strategy_result, valid_params) }

    context 'when the hook leaves the invitation pending (happy path)' do
      before do
        logic.raise_concerns
      end

      it 'reloads the still-pending invitation via find_by_token' do
        expect(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .at_least(:once)
          .and_return(invitation)
        expect(Onetime::OrganizationMembership).not_to receive(:find_by_org_customer)
        logic.process
      end

      it 'returns success data carrying the pending invitation status' do
        allow(invitation).to receive(:status).and_return('pending')
        result = logic.process
        expect(result[:record][:auto_login]).to be true
        expect(result[:record][:role]).to eq('member')
        expect(result[:record][:invitation_status]).to eq('pending')
      end

      it 'creates the Rodauth account via internal_request with the invite_token' do
        expect(Auth::Config).to receive(:create_account).with(
          login: normalized_email,
          password: valid_password,
          params: { 'invite_token' => invite_token }
        )
        logic.process
      end

      it 'returns success_data with the expected record wrapper keys' do
        result = logic.process
        expect(result).to have_key(:record)
        expect(result[:record]).to include(:user_id, :organization, :role, :invitation_status, :auto_login)
      end

      it 'sets up the session for auto-login' do
        session['csrf'] = 'issued-before-signup'
        logic.process
        expect(session).not_to have_key('csrf')
        expect(session_options[:renew]).to be true
        expect(session['authenticated']).to be true
        expect(session['external_id']).to eq('ext-new-123')
        expect(session['account_id']).to eq(123)
      end

      # #4391 — the auto-login session must carry the active_session_id_hmac
      # join key (stringified) so Onetime::Session::ActiveSessionGate can join it to the
      # account_active_session_keys row instead of exempting it forever. The
      # symbol-keyed Rodauth defaults are stringified so the persisted (JSON)
      # blob matches a browser login's.
      it 'stamps the active-session join key through a real Rodauth login-session' do
        logic.process
        expect(Auth::Config).to have_received(:internal_request_eval).with(account_id: 123)
        expect(session['active_session_id_hmac']).to eq('stamped-join-key')
        expect(session['active_session_id']).to eq('raw-active-session-id')
        expect(session['authenticated_by']).to eq(['password'])
      end

      it 'logs the pending-accept signup event on the auth logger' do
        expect(auth_logger_double).to receive(:info).with(
          'User signed up; invitation pending explicit accept',
          hash_including(event: 'invite.signup_pending_accept', result: :success)
        )
        logic.process
      end
    end

    # P1 STRAND FIX. establish_active_session runs AFTER create_rodauth_account
    # has committed the account + customer, and the invitation is deliberately
    # left pending. If that step raises and the error propagates, signup fails
    # post-commit: on retry the email exists in authdb + Redis, so raise_concerns
    # short-circuits to raise_signup_unavailable and the invitee is permanently
    # stranded. The fix contains the failure in setup_session: log loudly and
    # degrade to a gate-exempt session so the account is NOT stranded and POST
    # /accept can still proceed against the session this endpoint established.
    context 'when establish_active_session fails after the account is committed (P1 strand fix)' do
      before do
        allow(Auth::Config).to receive(:internal_request_eval)
          .and_raise(StandardError.new('authdb connection reset'))
        logic.raise_concerns
      end

      it 'does not strand the invitee: signup still completes successfully' do
        result = logic.process
        expect(result[:record][:auto_login]).to be true
        expect(result[:record][:invitation_status]).to eq(invitation.status)
      end

      it 'establishes a working (authenticated) session so POST /accept can proceed' do
        logic.process
        expect(session_options[:renew]).to be true
        expect(session['authenticated']).to be true
        expect(session['external_id']).to eq('ext-new-123')
        expect(session['account_id']).to eq(123)
      end

      it 'degrades to a gate-exempt session with no active-session join key' do
        logic.process
        # No join key means Onetime::Session::ActiveSessionGate#applicable? returns false
        # (verdict :skipped) rather than refusing the request — the pre-#4391
        # shape, self-healing on the invitee's next real login.
        expect(session).not_to have_key('active_session_id_hmac')
        expect(session).not_to have_key('active_session_id')
      end

      it 'logs the failure loudly on the auth logger (fail-loud, not swallowed)' do
        expect(auth_logger_double).to receive(:error).with(
          /Active-session establishment failed/,
          hash_including(account_id: 123)
        )
        logic.process
      end

      it 'emits the operator security event (:invite_signup_active_session_FAILED at error level)' do
        # The structured event is the machine-readable half of the fail-loud
        # signal (dashboards/alerts key on it, not the freeform log line). Assert
        # it explicitly so the security signal can't silently regress.
        expect(Auth::Logging).to receive(:log_auth_event).with(
          :invite_signup_active_session_FAILED,
          hash_including(level: :error, account_id: 123, external_id: 'ext-new-123')
        )
        logic.process
      end
    end

    context 'when Rodauth reports the login is already taken (create race, #3856)' do
      # An account created between the raise_concerns pre-check and Rodauth's
      # insert surfaces as an InternalRequestError with a "already an account
      # with this login" field error. That path must return the same generic
      # signup_unavailable error as the pre-check so the race window doesn't
      # reopen the account-existence oracle.
      before do
        race_error              = Rodauth::InternalRequestError.new('There was an error creating your account')
        race_error.field_errors = { 'login' => 'already an account with this login' }
        allow(Auth::Config).to receive(:create_account).and_raise(race_error)
        logic.raise_concerns
      end

      it 'raises the same generic signup_unavailable error as the pre-check' do
        expect { logic.process }.to raise_error(Onetime::FormError) do |err|
          expect(err.message).to eq(described_class::SIGNUP_UNAVAILABLE_MESSAGE)
          expect(err.error_type).to eq('signup_unavailable')
        end
      end
    end

    context 'when Rodauth rejects the signup for a non-race validation reason' do
      # A Rodauth rule for the password that this class does not know (a
      # server-side password plugin) forwards the field error with the
      # generic 'validation_error' sentinel, so clients keying on error_type
      # never see it absent from this endpoint.
      before do
        validation_error              = Rodauth::InternalRequestError.new('There was an error creating your account')
        validation_error.field_errors = { 'password' => 'invalid password, does not meet requirements' }
        allow(Auth::Config).to receive(:create_account).and_raise(validation_error)
        logic.raise_concerns
      end

      it 'forwards the field error with the validation_error sentinel' do
        expect { logic.process }.to raise_error(Onetime::FormError) do |err|
          expect(err.message).to eq('invalid password, does not meet requirements')
          expect(err.field).to eq(:password)
          expect(err.error_type).to eq('validation_error')
        end
      end
    end

    context 'when Rodauth rejects the invited address itself' do
      # The email validation refuses with an error on the login. The invitee
      # does not fill in that field, and an address with an account never
      # gets this far, so the answer is the generic one.
      before do
        login_error              = Rodauth::InternalRequestError.new('There was an error creating your account')
        login_error.field_errors = { 'login' => 'invalid login, not a valid email address' }
        allow(Auth::Config).to receive(:create_account).and_raise(login_error)
        logic.raise_concerns
      end

      it 'raises the same generic signup_unavailable error as the pre-check' do
        expect { logic.process }.to raise_error(Onetime::FormError) do |err|
          expect(err.message).to eq(described_class::SIGNUP_UNAVAILABLE_MESSAGE)
          expect(err.field).to be_nil
          expect(err.error_type).to eq('signup_unavailable')
        end
      end
    end

    # One answer for every create-account refusal that names no field.
    # raise_concerns has answered for an address that has an account before
    # Rodauth runs, so a second answer shape here would tell the caller that
    # the invited address has none. The refusals in before_create_account
    # (sign-up policy, an account or customer record that appeared after the
    # pre-check, an invitation that changed, an unfinished closure) arrive as
    # an InternalRequestError with the create-account flash and no field
    # errors.
    context 'when Rodauth refuses the signup without a field error' do
      def capture_form_error
        yield
        nil
      rescue Onetime::FormError => ex
        ex
      end

      # The answer for an address without an account that the create-account
      # step refuses.
      def create_step_answer(refusal)
        allow(Auth::Config).to receive(:create_account).and_raise(refusal)
        logic.raise_concerns
        capture_form_error { logic.process }
      end

      # The answer raise_concerns gives for an address that has an account.
      def existing_account_answer
        allow(Onetime::Customer).to receive(:email_exists?)
          .with(normalized_email)
          .and_return(true)
        capture_form_error { described_class.new(strategy_result, valid_params).raise_concerns }
      end

      shared_examples 'the generic signup_unavailable answer' do
        it 'answers exactly as the pre-check does for an address with an account', :aggregate_failures do
          refused  = create_step_answer(refusal)
          existing = existing_account_answer

          expect(refused).not_to be_nil
          expect(existing).not_to be_nil

          # The HTTP edge picks the status by exception class (422 for
          # Onetime::FormError), so the class stands in for the status.
          expect(refused.class).to eq(existing.class)
          expect(refused.message).to eq(existing.message)
          expect(refused.error_type).to eq(existing.error_type)
          expect(refused.field).to eq(existing.field)
          expect(refused.to_h).to eq(existing.to_h)

          expect(refused.message).to eq(described_class::SIGNUP_UNAVAILABLE_MESSAGE)
          expect(refused.error_type).to eq('signup_unavailable')
          expect(refused.field).to be_nil
        end

        it 'records the real cause on the auth logger' do
          expect(auth_logger_double).to receive(:error).with(
            'Rodauth internal_request error',
            hash_including(exception: refusal)
          )
          create_step_answer(refusal)
        end

        it 'establishes no session and leaves the invitation pending' do
          expect(invitation).not_to receive(:accept!)
          expect(invitation).not_to receive(:decline!)

          create_step_answer(refusal)

          expect(session).to be_empty
          expect(invitation.pending?).to be true
        end
      end

      context 'with the create-account flash and no field errors (a hook refusal)' do
        let(:refusal) do
          Rodauth::InternalRequestError.new('Unable to create account').tap do |ex|
            ex.flash        = 'Unable to create account'
            ex.field_errors = {}
          end
        end

        it_behaves_like 'the generic signup_unavailable answer'
      end

      # An internal failure of the internal request (Rodauth raises it with a
      # plain message). The answer stays the generic one: after the pre-check
      # any other answer is given to addresses without an account only. The
      # error log line carries the cause.
      context 'with neither a flash nor field errors (an internal failure)' do
        let(:refusal) do
          Rodauth::InternalRequestError.new('must set domain in configuration')
        end

        it_behaves_like 'the generic signup_unavailable answer'
      end

      context 'with the create-account flash and a field error' do
        let(:refusal) do
          Rodauth::InternalRequestError.new('Unable to create account').tap do |ex|
            ex.flash        = 'Unable to create account'
            ex.field_errors = { 'password' => 'invalid password, does not meet requirements' }
          end
        end

        it 'forwards the field error, not the generic answer', :aggregate_failures do
          answer = create_step_answer(refusal)

          expect(answer.message).to eq('invalid password, does not meet requirements')
          expect(answer.field).to eq(:password)
          expect(answer.error_type).to eq('validation_error')
        end
      end
    end

    context 'when the account row is missing after create_account' do
      # Mirrors signup_and_accept.rb:228 — create_account succeeded with no
      # error, but the followup .where(email: ...).first lookup returns nil.
      # We trigger this by stubbing .first to nil so the account branch raises
      # before the customer-missing branch (which has its own assertion).
      before do
        allow(accounts_ds).to receive(:first).and_return(nil)
        logic.raise_concerns
      end

      it 'raises a form error indicating account creation failed' do
        expect { logic.process }.to raise_error(Onetime::FormError, /Failed to create account/)
      end
    end

    context 'when find_by_token returns nil after signup' do
      # Defensive: if anything wiped token_lookup mid-flight (cache flush,
      # operator action, concurrent revoke), surface a user-visible error
      # rather than handing back a half-baked success.
      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(invitation, nil)
        logic.raise_concerns
      end

      it 'raises a form error on the token field' do
        expect { logic.process }.to raise_error(Onetime::FormError) do |err|
          expect(err.message).to match(/Invitation no longer available/)
          expect(err.field).to eq(:token)
        end
      end
    end

    context 'when find_by_token returns a non-pending invitation' do
      let(:active_invitation) do
        inv = build_mock_invitation(
          objid: 'inv-active-789',
          token: nil,
          invited_email: invited_email,
          role: 'member',
          organization: organization,
          organization_objid: 'org-test-123',
          status: 'active',
          'pending?' => false,
          'active?' => true,
          'expired?' => false
        )
        allow(inv).to receive(:joined_at).and_return(Time.now.to_i)
        inv
      end

      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_token)
          .with(invite_token)
          .and_return(invitation, active_invitation)
        logic.raise_concerns
      end

      it 'raises a form error on the token field' do
        expect { logic.process }.to raise_error(Onetime::FormError, /Invitation no longer available/)
      end
    end
  end

  # ADR-034#restrict-to-is-an-access-control-not-a-display-preference /
  # #reject-as-not-found-not-forbidden (#4139) — `restrict_to` enforcement.
  #
  # POST /:token/signup is a pre-auth PASSWORD surface: it takes a password
  # from an unauthenticated caller, creates a password account and mints a
  # session. Auth::RestrictTo's Rodauth gate cannot reach it (the account is
  # created via internal_request, which is exempt per
  # ADR-034#reject-as-not-found-not-forbidden because its synthesized env
  # has no Host), so the policy is applied here, where the request host IS
  # known.
  #
  # The gate rejects as NOT-FOUND
  # (ADR-034#reject-as-not-found-not-forbidden) and rejects the WHOLE
  # endpoint rather than only suppressing the autologin: this endpoint
  # never accepts the
  # invitation (the frontend POSTs /:token/accept next, auth=sessionauth), so
  # an account without a session accepts nothing either — it just leaves an
  # unusable password account behind that then blocks tenant SSO from creating
  # a clean one (the H-3 refusal in apps/web/auth/config/hooks/omniauth.rb).
  describe 'restrict_to enforcement (ADR-034#restrict-to-is-an-access-control-not-a-display-preference / #reject-as-not-found-not-forbidden, #4139)' do
    let(:display_domain) { 'signin.acme.example' }

    let(:tenant_strategy_result) do
      build_strategy_result(
        session: session,
        user: nil,
        authenticated: false,
        metadata: {
          ip: client_ip,
          domain_strategy: :custom,
          display_domain: display_domain,
        }
      )
    end

    let(:rate_limiter) { instance_double(Onetime::Security::InviteTokenRateLimiter) }

    subject(:logic) { described_class.new(tenant_strategy_result, valid_params) }

    before do
      # The gate consults the model-owned resolver
      # (ADR-034#resolution-is-model-owned) through Auth::RestrictTo, which
      # gathers its inputs from live per-host state (CustomDomain +
      # SigninConfig lookups). Stub at THAT seam only, and drive it with real
      # RestrictToResolution values so the semantics under test — including
      # :unavailable rejecting everything — stay the model's, not the spec's.
      # (Resolution itself is covered in the SigninConfig and
      # Auth::RestrictTo specs; re-deriving it here would be the drift that
      # decision exists to prevent.)
      allow(Auth::RestrictTo).to receive(:allows?) do |_env, method_name|
        resolution.allows?(method_name)
      end
      # The other host policy, covered in its own describe below. Open here,
      # so every rejection in this group is the restriction's.
      allow(Auth::SigninGate).to receive(:signin_allowed?).and_return(true)

      allow(Onetime::Security::InviteTokenRateLimiter).to receive(:new)
        .with(client_ip)
        .and_return(rate_limiter)
      allow(rate_limiter).to receive(:check!)
      allow(rate_limiter).to receive(:record_attempt)
      allow(Onetime::OrganizationMembership).to receive(:find_by_token)
        .with(invite_token)
        .and_return(invitation)
      allow(Onetime::Customer).to receive(:email_exists?)
        .with(normalized_email)
        .and_return(false)
      allow(Auth::Config).to receive(:create_account).and_return(nil)
      allow(Auth::Logging).to receive(:log_auth_event)
    end

    def resolution_for(state, value, source = :domain)
      klass = Onetime::CustomDomain::SigninConfig::RestrictToResolution
      case state
      when :unrestricted then klass.unrestricted(source)
      when :restricted   then klass.restricted(value, source)
      when :unavailable  then klass.unavailable(value, source)
      end
    end

    context 'on an unrestricted host (unchanged behavior)' do
      let(:resolution) { resolution_for(:unrestricted, nil, :global) }

      it 'lets signup proceed' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'on a host restricted to password (unchanged behavior)' do
      let(:resolution) { resolution_for(:restricted, 'password') }

      it 'lets signup proceed' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    it 'asks about `password` for the host this request arrived on' do
      # Plumbing check: the logic layer receives a StrategyResult, not the
      # Rack env, so it rebuilds the two keys Auth::RestrictTo reads. A host
      # that never reaches the resolver is a gate that never fires.
      expect(Auth::RestrictTo).to receive(:allows?).with(
        {
          'onetime.domain_strategy' => :custom,
          'onetime.display_domain' => display_domain,
        },
        'password'
      ).and_return(true)

      logic.raise_concerns
    end

    %w[sso email_auth webauthn].each do |method_name|
      context "on a host restricted to #{method_name}" do
        let(:resolution) { resolution_for(:restricted, method_name) }

        it 'rejects as not-found, not 403' do
          expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
        end

        it 'creates no account' do
          expect(Auth::Config).not_to receive(:create_account)
          expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
        end

        it 'establishes no session' do
          expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
          expect(session).to be_empty
        end

        # THE LOAD-BEARING ASSERTION. The invitation must survive the
        # rejection intact and still pending: the invitee signs in by the
        # method this host does offer (or on the canonical host, which is what
        # the invitation email links to) and completes the join through the
        # normal POST /:token/accept. A gate that consumed or accepted the
        # invitation would trade a session leak for a lost invitation.
        it 'leaves the invitation untouched and still pending' do
          expect(invitation).not_to receive(:accept!)
          expect(invitation).not_to receive(:decline!)
          expect(Onetime::OrganizationMembership).not_to receive(:find_by_token)

          expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
          expect(invitation.pending?).to be true
        end

        it 'runs before the rate limiter so a dark endpoint costs no budget' do
          expect(Onetime::Security::InviteTokenRateLimiter).not_to receive(:new)
          expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
        end

        it 'logs the rejection with the host and the refused method' do
          expect(Auth::Logging).to receive(:log_auth_event).with(
            :restrict_to_route_rejected,
            hash_including(
              route: :invite_signup,
              auth_method: 'password',
              host: display_domain
            )
          )
          expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
        end
      end
    end

    context 'when resolution is :unavailable (fail-closed)' do
      # Dormant credentials, a globally-disabled method, or a global/domain
      # conflict. Nothing is permitted — never widen back to password.
      let(:resolution) { resolution_for(:unavailable, 'sso', :conflict) }

      it 'rejects as not-found' do
        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
      end

      it 'creates no account and no session' do
        expect(Auth::Config).not_to receive(:create_account)
        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
        expect(session).to be_empty
      end
    end
  end

  # ADR-024 / ADR-034#invite-signup-is-gated: whether the host offers sign-in at
  # all. `restrict_to` does not answer that, and Auth::SigninGate skips the
  # internal request that creates the account, so the endpoint asks for itself.
  #
  # Auth::SigninGate and the SigninConfig resolver are the real ones here; only
  # the per-domain record is a double. Nothing restricts the method on these
  # hosts, so every rejection below is this gate's.
  describe 'sign-in opt-in enforcement (ADR-024)' do
    let(:display_domain) { 'secrets.acme.example' }
    let(:domain_strategy) { :custom }
    let(:custom_domain) do
      instance_double(
        Onetime::CustomDomain,
        identifier: 'domain-acme-123',
        display_domain: display_domain,
        primary_organization: organization
      )
    end
    let(:custom_domain_lookup) { Onetime::CustomDomain::Lookup.found(display_domain, custom_domain) }
    let(:signin_config) { nil }
    let(:rate_limiter) { instance_double(Onetime::Security::InviteTokenRateLimiter) }

    let(:host_strategy_result) do
      build_strategy_result(
        session: session,
        user: nil,
        authenticated: false,
        metadata: {
          ip: client_ip,
          domain_strategy: domain_strategy,
          display_domain: display_domain,
          custom_domain_lookup: custom_domain_lookup,
        }
      )
    end

    subject(:logic) { described_class.new(host_strategy_result, valid_params) }

    before do
      allow(Auth::RestrictTo).to receive(:allows?).and_return(true)
      allow(Onetime::CustomDomain::SigninConfig).to receive(:find_by_domain_id)
        .with('domain-acme-123').and_return(signin_config)
      allow(Onetime::Security::InviteTokenRateLimiter).to receive(:new)
        .with(client_ip).and_return(rate_limiter)
      allow(rate_limiter).to receive(:check!)
      allow(rate_limiter).to receive(:record_attempt)
      allow(Onetime::OrganizationMembership).to receive(:find_by_token)
        .with(invite_token).and_return(invitation)
      allow(Onetime::Customer).to receive(:email_exists?).with(normalized_email).and_return(false)
      allow(Auth::Config).to receive(:create_account).and_return(nil)
      allow(Auth::Logging).to receive(:log_auth_event)
    end

    def signin_config_double(enabled: true, signin_enabled: true)
      instance_double(
        Onetime::CustomDomain::SigninConfig,
        domain_id: 'domain-acme-123',
        enabled?: enabled,
        signin_enabled?: signin_enabled
      )
    end

    shared_examples 'a host without sign-in' do
      it 'rejects as not-found with the body of the restrict_to gate' do
        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound) do |refusal|
          allow(Auth::RestrictTo).to receive(:allows?).and_return(false)
          expect { described_class.new(host_strategy_result, valid_params).raise_concerns }
            .to raise_error(Onetime::RecordNotFound) { |other| expect(refusal.to_h).to eq(other.to_h) }
        end
      end

      it 'creates no account and no session' do
        expect(Auth::Config).not_to receive(:create_account)

        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
        expect(session).to be_empty
      end

      it 'refuses before the rate limiter and the token are touched' do
        expect(Onetime::Security::InviteTokenRateLimiter).not_to receive(:new)
        expect(Onetime::OrganizationMembership).not_to receive(:find_by_token)

        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
      end

      it 'logs the rejection the way the gate logs a Rodauth route, without the path' do
        expect(Auth::Logging).to receive(:log_auth_event).with(
          :signin_gate_route_rejected,
          level: :info,
          route: :invite_signup,
          axis: :signin,
          domain_strategy: domain_strategy,
          host: display_domain,
        )

        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
      end
    end

    context 'on a custom domain with no sign-in config' do
      it_behaves_like 'a host without sign-in'
    end

    context 'on a custom domain whose config is not enabled' do
      let(:signin_config) { signin_config_double(enabled: false) }

      it_behaves_like 'a host without sign-in'
    end

    context 'on a custom domain that turned sign-in off' do
      let(:signin_config) { signin_config_double(signin_enabled: false) }

      it_behaves_like 'a host without sign-in'
    end

    context 'on a custom domain that turned sign-in on' do
      let(:signin_config) { signin_config_double }

      it 'lets signup proceed' do
        expect { logic.raise_concerns }.not_to raise_error
      end

      # An invitation works where self-registration is closed.
      it 'does not consult the sign-up setting' do
        expect(Auth::SigninGate).not_to receive(:signup_allowed?)
        expect(Onetime::CustomDomain::SignupConfig).not_to receive(:find_by_domain_id)

        expect { logic.raise_concerns }.not_to raise_error
      end

      context 'when AUTH_SIGNIN is off for the install' do
        before do
          allow(Onetime::CustomDomain::SigninConfig).to receive(:global_signin_enabled).and_return(false)
        end

        it_behaves_like 'a host without sign-in'
      end
    end

    context 'on the canonical host' do
      let(:domain_strategy) { :canonical }
      let(:display_domain) { 'onetimesecret.com' }
      let(:custom_domain_lookup) { Onetime::CustomDomain::Lookup.absent(display_domain) }

      it 'lets signup proceed when sign-in is on' do
        expect { logic.raise_concerns }.not_to raise_error
      end

      context 'when AUTH_SIGNIN is off' do
        before do
          allow(Onetime::CustomDomain::SigninConfig).to receive(:global_signin_enabled).and_return(false)
        end

        it_behaves_like 'a host without sign-in'
      end
    end

    # The middleware answers :invalid when it could not classify the host. Such
    # a host does not get the operator's own default.
    context 'on a host that could not be classified' do
      let(:domain_strategy) { :invalid }
      let(:custom_domain_lookup) { Onetime::CustomDomain::Lookup.absent(display_domain) }

      it_behaves_like 'a host without sign-in'
    end

    # 503, never 404: the gate must not state an opt-out it did not read.
    context 'when the sign-in policy cannot be read' do
      it 'raises on a failed SigninConfig read and touches nothing' do
        allow(Onetime::CustomDomain::SigninConfig).to receive(:find_by_domain_id)
          .with('domain-acme-123').and_raise(Redis::CannotConnectError.new('policy read failed'))
        expect(Onetime::OrganizationMembership).not_to receive(:find_by_token)
        expect(Auth::Config).not_to receive(:create_account)

        expect { logic.raise_concerns }.to raise_error(Onetime::SigninPolicyUnavailable)
      end

      context 'because the domain record could not be read' do
        let(:custom_domain_lookup) do
          Onetime::CustomDomain::Lookup.read_failed(
            display_domain, Redis::CannotConnectError.new('identity read failed')
          )
        end

        it 'raises' do
          expect { logic.raise_concerns }.to raise_error(Onetime::SigninPolicyUnavailable)
        end
      end
    end

    # ADR-055: the invitation must be from the organization of the domain.
    context "on a custom domain that turned sign-in on, for another organization's invitation" do
      let(:signin_config) do
        instance_double(
          Onetime::CustomDomain::SigninConfig,
          enabled?: true, signin_enabled?: true, sso_enabled?: false,
        )
      end
      let(:custom_domain) do
        instance_double(
          Onetime::CustomDomain,
          identifier: 'domain-acme-123',
          display_domain: display_domain,
          primary_organization: build_mock_organization(objid: 'org-of-the-domain'),
        )
      end

      before { allow(Auth::SigninGate).to receive(:signin_allowed?).and_return(true) }

      it 'answers as it answers a token that does not exist', :aggregate_failures do
        allow(Auth::Logging).to receive(:log_auth_event)

        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound)
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:invite_signup_refused_other_organization, hash_including(host: display_domain))
      end
    end

    it 'judges the host that the restrict_to gate judges' do
      asked = []
      allow(Auth::RestrictTo).to receive(:allows?) do |env, _method|
        asked << env.dup
        true
      end
      allow(Auth::SigninGate).to receive(:signin_allowed?) do |env|
        asked << env.dup
        true
      end

      logic.raise_concerns

      expect(asked.length).to eq(2)
      expect(asked.first).to eq(asked.last)
      expect(asked.first).to include(
        'onetime.domain_strategy' => :custom,
        'onetime.display_domain' => display_domain,
      )
    end
  end

  # Integration-style tests (require full app boot with Valkey)
  describe 'integration behavior', type: :integration do
    # These tests use ProductionConfigHelper and require:
    # - Valkey running on port 2163
    # - AUTH_DATABASE_URL configured

    it 'POST /api/invite/:token/signup with valid token creates account and accepts invitation'
    it 'POST /api/invite/:token/signup sets session cookie for auto-login'
    it 'POST /api/invite/:token/signup returns 200 with organization details'
    it 'POST /api/invite/:token/signup returns 404 for non-existent token'
    it 'POST /api/invite/:token/signup returns 422 for expired invitation'
    it 'POST /api/invite/:token/signup returns 422 with the generic signup_unavailable error when the email already has an account'
    it 'POST /api/invite/:token/signup returns 429 when rate limited'
  end
end

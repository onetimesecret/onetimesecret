# apps/web/auth/spec/unit/credential_failure_code_spec.rb
#
# frozen_string_literal: true

# The one seam between Rodauth's error reasons and the stable failure codes
# (#4469): apps/web/auth/credential_failure_code.rb, called from the
# set_error_reason override in config/overrides/failure_code.rb.
#
# No Rodauth instance and no boot: the policy is a table plus one function
# over a Hash, which is all the override hands it. What is locked in:
#
#   - a rejected credential replaces whatever the router stashed;
#   - a login-required refusal keeps the router's anonymous reason;
#   - every other Rodauth reason withdraws the stash, so an unrelated 401
#     (an invalid key) stays uncoded;
#   - the credential codes are never finer than `invalid_credentials`, so
#     Rodauth's `no matching login` / `invalid password` split is not
#     reproduced on the wire as a code.
#
# Run:
#   bundle exec rspec apps/web/auth/spec/unit/credential_failure_code_spec.rb

require_relative '../spec_helper'
require_relative '../../credential_failure_code'

RSpec.describe Auth::CredentialFailureCode do
  let(:env_key) { Onetime::Session::FailureCode::ENV_KEY }

  def env_with(reason)
    reason ? { env_key => reason } : {}
  end

  describe 'vocabulary' do
    it 'maps every credential reason to a code in the credential scope' do
      described_class::CREDENTIAL_REASONS.each_value do |code|
        expect(Onetime::Session::FailureCode.credential?(code)).to be(true), "#{code} is not a credential code"
      end
    end

    it 'never distinguishes an unknown login from a wrong password' do
      expect(described_class::CREDENTIAL_REASONS.fetch(:no_matching_login))
        .to eq(described_class::CREDENTIAL_REASONS.fetch(:invalid_password))
    end

    it 'maps every session reason to an evaluator reason, or keeps the stash' do
      described_class::SESSION_REASONS.each_value do |mapped|
        next if mapped.nil?

        expect(Onetime::Session::FailureCode::SESSION_REASON_SCOPES).to have_key(mapped)
      end
    end

    it 'codes the 403 refusals with codes Rodauth already distinguishes by message' do
      expect(described_class::CREDENTIAL_REASONS.fetch(:account_locked_out)).to eq(:account_locked)
      expect(described_class::CREDENTIAL_REASONS.fetch(:unverified_account)).to eq(:account_unverified)
    end

    it 'keeps the two tables disjoint' do
      keys = described_class::CREDENTIAL_REASONS.keys + described_class::SESSION_REASONS.keys
      expect(keys.tally.select { |_reason, count| count > 1 }).to be_empty
    end
  end

  describe '.record' do
    it 'stashes invalid_credentials for a rejected login, replacing the anonymous stash' do
      env = env_with(:session_missing)

      expect(described_class.record(env, :no_matching_login)).to eq(:invalid_credentials)
      expect(env[env_key]).to eq(:invalid_credentials)

      env = env_with(:session_missing)
      expect(described_class.record(env, :invalid_password)).to eq(:invalid_credentials)
    end

    it 'stashes invalid_credentials for a rejected password confirmation on a logged-in request' do
      env = env_with(nil)

      expect(described_class.record(env, :invalid_password)).to eq(:invalid_credentials)
      # change-password names the current password apart (Rodauth 2.45.0
      # change_password.rb:39); the code is the same.
      expect(described_class.record(env_with(nil), :invalid_previous_password)).to eq(:invalid_credentials)
    end

    it 'stashes invalid_credentials for a rejected second factor or passkey' do
      %i[invalid_otp_auth_code invalid_recovery_code invalid_webauthn_auth_param
         webauthn_user_verification_required].each do |reason|
        expect(described_class.record(env_with(nil), reason)).to eq(reason && :invalid_credentials)
      end
    end

    it 'keeps the router stash for a login-required refusal' do
      env = env_with(:not_authenticated)

      expect(described_class.record(env, :login_required)).to eq(:not_authenticated)
      expect(env[env_key]).to eq(:not_authenticated)
    end

    it 'leaves a login-required refusal uncoded when nothing was stashed' do
      env = env_with(nil)

      expect(described_class.record(env, :login_required)).to be_nil
      expect(env).not_to have_key(env_key)
    end

    it 'stashes account_locked and account_unverified for the 403 refusals' do
      expect(described_class.record(env_with(:session_missing), :account_locked_out)).to eq(:account_locked)
      expect(described_class.record(env_with(:session_missing), :unverified_account)).to eq(:account_unverified)
    end

    it 'stashes awaiting_mfa for a route that needs the second factor' do
      expect(described_class.record(env_with(nil), :two_factor_need_authentication)).to eq(:awaiting_mfa)
    end

    it 'withdraws the stash for any other reason so the response stays uncoded' do
      %i[
        invalid_verify_account_key
        invalid_reset_password_key
        invalid_email_auth_key
        invalid_unlock_account_key
        already_logged_in
        inactive_session
        two_factor_not_setup
        two_factor_already_authenticated
        duplicate_webauthn_id
      ].each do |reason|
        env = env_with(:session_missing)

        expect(described_class.record(env, reason)).to be_nil
        expect(env).not_to have_key(env_key), "#{reason} left a stash behind"
      end
    end

    it 'withdraws the stash for a nil reason' do
      env = env_with(:session_missing)

      expect(described_class.record(env, nil)).to be_nil
      expect(env).to be_empty
    end

    it 'accepts a String reason' do
      expect(described_class.record(env_with(nil), 'invalid_password')).to eq(:invalid_credentials)
    end

    it 'tolerates a non-Hash env (an internal request with no Rack env)' do
      expect { described_class.record(nil, :invalid_password) }.not_to raise_error
      expect(described_class.record(nil, :invalid_password)).to be_nil
    end
  end

  # The reasons the JSON error body names under `reason`, beside the message
  # (config/overrides/failure_code.rb writes it). Apart from the code tables:
  # the response stays uncoded.
  describe '.body_reason' do
    it 'names an invalid verification key, from a Symbol or a String' do
      expect(described_class.body_reason(:invalid_verify_account_key)).to eq('invalid_verify_account_key')
      expect(described_class.body_reason('invalid_verify_account_key')).to eq('invalid_verify_account_key')
    end

    # Rodauth answers a locked-out authenticator code on POST /auth/otp-auth
    # with 403 and a message of its own. The challenge page reads reasons,
    # not message text, and the same route answers 403 for other refusals.
    it 'names an authenticator-code lockout' do
      expect(described_class.body_reason(:otp_locked_out)).to eq('otp_locked_out')
    end

    # The sign-in link page shows its confirm step on this reason.
    it 'names a sign-in link that needs a confirmation' do
      expect(described_class.body_reason(:email_auth_confirmation_required)).to eq('email_auth_confirmation_required')
    end

    it 'names no reason that is answered with a code, so the body never says more than the code' do
      (described_class::CREDENTIAL_REASONS.keys + described_class::SESSION_REASONS.keys).each do |reason|
        expect(described_class.body_reason(reason)).to be_nil, "#{reason} would be named in the body"
      end
    end

    it 'names nothing for the other key reasons, an unknown reason or nil' do
      %i[
        invalid_reset_password_key
        invalid_email_auth_key
        invalid_unlock_account_key
        already_logged_in
        password_does_not_meet_requirements
        not_a_rodauth_reason
      ].each do |reason|
        expect(described_class.body_reason(reason)).to be_nil, "#{reason} would be named in the body"
      end
      expect(described_class.body_reason(nil)).to be_nil
    end
  end
end

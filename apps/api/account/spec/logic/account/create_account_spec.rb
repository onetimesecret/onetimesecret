# apps/api/account/spec/logic/account/create_account_spec.rb
#
# frozen_string_literal: true

# Unit tests for CreateAccount logic, focused on per-domain signup validation.
#
# Run with:
#   tests/lanes/run --only apps/api/account/spec/logic/account/create_account_spec.rb

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'account/logic'

RSpec.describe AccountAPI::Logic::Account::CreateAccount do
  let(:email) { 'newuser@example.com' }
  let(:password) { 'securepassword123' }
  let(:custom_domain_name) { 'secrets.acme.com' }

  let(:session) do
    {
      'id' => 'test-session-123',
      'csrf' => 'test-csrf-token',
    }
  end

  let(:strategy_result) do
    double('StrategyResult',
      session: session,
      user: nil, # Anonymous - creating new account
      authenticated?: false,
      auth_method: :noauth,
      metadata: metadata
    )
  end

  let(:metadata) { {} }
  let(:params) { { 'login' => email, 'password' => password } }

  subject(:logic) { described_class.new(strategy_result, params) }

  before do
    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(OT).to receive(:li)
    allow(OT).to receive(:le)
    allow(OT).to receive(:conf).and_return(OT::Config.wrap({
      'site' => {
        'authentication' => {
          'autoverify' => 'false',
          'allowed_signup_domains' => nil,
          # Off, as in spec/config.test.yaml: these strategy results carry no
          # :ip, and since otto 2.13 the limiter charges an IP-less request
          # to its shared no-client-ip bucket instead of skipping it, so an
          # enabled limiter would lock every example after the cap.
          'create_account_rate_limit' => { 'enabled' => false },
        },
      },
      'features' => {},
    }))
    # Stub Truemail validation
    allow(Truemail).to receive(:validate).and_return(
      double(result: double(valid?: true), as_json: '{}')
    )
  end

  describe '#allowed_signup_domain?' do
    context 'when no display_domain is provided' do
      let(:metadata) { { display_domain: nil } }

      it 'delegates to SignupValidation with nil display_domain' do
        expect(Onetime::SignupValidation).to receive(:valid_signup_email?)
          .with(email, display_domain: nil, custom_domain_lookup: nil, domain_strategy: nil)
          .and_return(true)

        # Trigger the validation through raise_concerns
        allow(Onetime::Customer).to receive(:find_by_email).and_return(nil)
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when display_domain is provided' do
      let(:metadata) { { display_domain: custom_domain_name } }

      it 'delegates to SignupValidation with the display_domain' do
        expect(Onetime::SignupValidation).to receive(:valid_signup_email?)
          .with(email, display_domain: custom_domain_name, custom_domain_lookup: nil, domain_strategy: nil)
          .and_return(true)

        allow(Onetime::Customer).to receive(:find_by_email).and_return(nil)
        expect { logic.raise_concerns }.not_to raise_error
      end

      it 'raises FormError when domain validation fails' do
        expect(Onetime::SignupValidation).to receive(:valid_signup_email?)
          .with(email, display_domain: custom_domain_name, custom_domain_lookup: nil, domain_strategy: nil)
          .and_return(false)

        expect { logic.raise_concerns }.to raise_error(
          Onetime::FormError, /Is that a valid email address?/
        )
      end
    end

    context 'when per-domain config allows the email' do
      let(:metadata) { { display_domain: custom_domain_name } }
      let(:email) { 'user@acme.com' }

      it 'passes validation when email matches domain allowlist' do
        # SignupValidation handles the full resolution chain
        expect(Onetime::SignupValidation).to receive(:valid_signup_email?)
          .with(email, display_domain: custom_domain_name, custom_domain_lookup: nil, domain_strategy: nil)
          .and_return(true)

        allow(Onetime::Customer).to receive(:find_by_email).and_return(nil)
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when the request already resolved the tenant domain' do
      let(:custom_domain) { instance_double(Onetime::CustomDomain, identifier: 'domain-acme') }
      let(:signup_config) do
        instance_double(Onetime::CustomDomain::SignupConfig,
          enabled?: true, autoverify?: false, valid_signup_email?: false)
      end
      let(:metadata) do
        {
          display_domain: custom_domain_name,
          domain_strategy: :custom,
          custom_domain_lookup: Onetime::CustomDomain::Lookup.found(custom_domain_name, custom_domain),
        }
      end

      before do
        allow(Onetime::CustomDomain::SignupConfig).to receive(:find_by_domain_id)
          .with('domain-acme').and_return(signup_config)
      end

      it 'rejects an email outside the tenant allowlist when a second domain read fails (F1)' do
        logic # Autoverify resolves successfully against the request's domain.
        allow(Onetime::CustomDomain).to receive(:display_domain_id_for)
          .and_raise(Redis::CannotConnectError, 'domain index unavailable')

        expect { logic.raise_concerns }.to raise_error(Onetime::FormError, /Is that a valid email address?/)
        expect(signup_config).to have_received(:valid_signup_email?).with(email, domain: custom_domain)
        expect(Onetime::CustomDomain).not_to have_received(:display_domain_id_for)
      end

      it 'passes the shared lookup and host classification to validation' do
        expect(Onetime::SignupValidation).to receive(:valid_signup_email?)
          .with(email, display_domain: custom_domain_name,
            custom_domain_lookup: metadata[:custom_domain_lookup], domain_strategy: :custom)
          .and_return(true)

        expect { logic.raise_concerns }.not_to raise_error
      end

      it 'fails closed if the tenant config becomes unreadable after autoverify resolution' do
        logic
        allow(Onetime::CustomDomain::SignupConfig).to receive(:find_by_domain_id)
          .and_raise(Redis::CannotConnectError, 'config unavailable')

        expect { logic.raise_concerns }.to raise_error(Onetime::SignupPolicyUnavailable)
      end
    end

    context 'fallback to global config' do
      let(:metadata) { { display_domain: 'unknown-domain.com' } }

      before do
        allow(OT).to receive(:conf).and_return(OT::Config.wrap({
          'site' => {
            'authentication' => {
              'autoverify' => 'false',
              'allowed_signup_domains' => ['globally-allowed.com'],
            },
          },
          'features' => {},
        }))
      end

      it 'uses global config when SignupConfig is not found' do
        # The validation should fall through to global config
        expect(Onetime::SignupValidation).to receive(:valid_signup_email?)
          .with(email, display_domain: 'unknown-domain.com', custom_domain_lookup: nil, domain_strategy: nil)
          .and_call_original

        # Global config only allows globally-allowed.com
        allow(Onetime::CustomDomain).to receive(:from_display_domain).and_return(nil)

        expect { logic.raise_concerns }.to raise_error(Onetime::FormError)
      end
    end
  end

  describe '#process' do
    let(:new_customer) do
      instance_double(
        Onetime::Customer,
        objid: 'cust-123',
        extid: 'cust-123',
        custid: 'cust-123',
        email: email,
        obscure_email: 'n***r@example.com',
        role: 'customer',
        # BooleanFieldType canonicalizes to the STRING 'false', never a
        # real Ruby boolean — mirror the real model contract here.
        verified: 'false',
        account_verified?: false, mailbox_verified?: false,
        'verified=': nil,
        'verified_by=': nil,
        'role=': nil,
        'signup_domain_id=': nil,
        'provisioning_origin=': nil,
        'passphrase=': nil,
        'passphrase_encryption=': nil,
        save: true,
        expire_unless_verified!: true
      )
    end

    let(:custom_domain) do
      instance_double(
        Onetime::CustomDomain,
        identifier: 'domain-abc123',
        display_domain: custom_domain_name
      )
    end

    before do
      allow(Onetime::SignupValidation).to receive(:valid_signup_email?).and_return(true)
      allow(Onetime::Customer).to receive(:find_by_email).and_return(nil)
      allow(Onetime::Customer).to receive(:create!).and_return(new_customer)
      allow(logic).to receive(:send_verification_email)
      allow(I18n).to receive(:t).and_return('Check your email')
    end

    describe 'password hashing work' do
      let(:customer) { Onetime::Customer.new(email: email, role: 'customer') }
      let(:new_hash) { 'replacement-hash' }

      before do
        allow(logic).to receive(:send_verification_email).and_return(true)
        allow(customer).to receive(:expire_unless_verified!)
        expect(Argon2::Password).to receive(:create).with(password, customer.argon2_hash_cost)
          .once.and_return(new_hash)
      end

      it 'hashes the password once and saves the hash for a new account' do
        allow(Onetime::Customer).to receive(:create!).with(email: email).and_return(customer)
        expect(customer).to receive(:save) do
          expect(customer.passphrase).to eq(new_hash)
        end

        logic.raise_concerns
        logic.process
      end

      context 'for a duplicate signup' do
        before do
          customer.passphrase = 'existing-hash'
          customer.passphrase_encryption = '1'
          allow(Onetime::Customer).to receive(:find_by_email).with(email).and_return(customer)
        end

        shared_examples 'a duplicate signup that discards the new hash' do
          it 'hashes the password once without changing the existing passphrase' do
            logic.raise_concerns

            expect { logic.process }
              .not_to change { [customer.passphrase, customer.passphrase_encryption] }
          end
        end

        context 'when the mailbox is verified' do
          before { allow(customer).to receive(:mailbox_verified?).and_return(true) }

          include_examples 'a duplicate signup that discards the new hash'
        end

        context 'when the mailbox is unverified and a resend is allowed' do
          before do
            allow(customer).to receive(:mailbox_verified?).and_return(false)
            allow(logic).to receive(:claim_verification_resend_slot?).with(customer).and_return(true)
          end

          include_examples 'a duplicate signup that discards the new hash'
        end

        context 'when the mailbox is unverified and a resend is suppressed' do
          before do
            allow(customer).to receive(:mailbox_verified?).and_return(false)
            allow(logic).to receive(:claim_verification_resend_slot?).with(customer).and_return(false)
          end

          include_examples 'a duplicate signup that discards the new hash'
        end
      end
    end

    context 'when display_domain is provided and CustomDomain exists' do
      let(:metadata) { { display_domain: custom_domain_name } }

      it 'captures signup_domain_id on new customer' do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
          .with(custom_domain_name)
          .and_return(custom_domain)

        expect(new_customer).to receive(:signup_domain_id=).with('domain-abc123')

        logic.raise_concerns
        logic.process
      end
    end

    context 'when display_domain is provided but CustomDomain does not exist' do
      let(:metadata) { { display_domain: 'nonexistent.example.com' } }

      it 'does not set signup_domain_id' do
        allow(Onetime::CustomDomain).to receive(:load_by_display_domain)
          .with('nonexistent.example.com')
          .and_return(nil)

        expect(new_customer).not_to receive(:signup_domain_id=)

        logic.raise_concerns
        logic.process
      end
    end

    context 'when no display_domain is provided' do
      let(:metadata) { { display_domain: nil } }

      it 'does not attempt to capture signup_domain_id' do
        expect(Onetime::CustomDomain).not_to receive(:load_by_display_domain)
        expect(new_customer).not_to receive(:signup_domain_id=)

        logic.raise_concerns
        logic.process
      end

      it 'gives the new, unverified account its expiry after saving it' do
        expect(new_customer).to receive(:save).ordered
        expect(new_customer).to receive(:expire_unless_verified!).ordered

        logic.raise_concerns
        logic.process
      end
    end

    # send_verification_email answers :throttled when the address already
    # got its one verification email for the window, and false when delivery
    # raised. Only the second is a mail problem for the operator to fix.
    context 'when the new account gets no verification email' do
      before { allow(OT).to receive(:lw) }

      it 'warns about mail configuration when delivery failed' do
        allow(logic).to receive(:send_verification_email).and_return(false)

        logic.raise_concerns
        logic.process

        expect(OT).to have_received(:lw).with(/Verification email failed .*Fix emailer config/)
      end

      it 'does not report a mail failure when the address window held the email back' do
        allow(logic).to receive(:send_verification_email).and_return(:throttled)
        allow(OT).to receive(:info)

        logic.raise_concerns
        logic.process

        expect(OT).not_to have_received(:lw)
        expect(OT).to have_received(:info).with(/Verification email not sent .*already sent/)
      end
    end

    context 'when account already exists' do
      let(:existing_customer) do
        instance_double(
          Onetime::Customer,
          objid: 'existing-cust-123',
          extid: 'existing-cust-123',
          obscure_email: 'e***g@example.com',
          role: 'customer',
          # Stored form is the canonical STRING 'true' (BooleanFieldType);
          # the predicate account_verified? is the correct read.
          verified: 'true',
          account_verified?: true, mailbox_verified?: true,
          hash_passphrase: nil
        )
      end

      let(:metadata) { { display_domain: custom_domain_name } }

      it 'does not capture signup_domain_id for existing accounts' do
        allow(Onetime::Customer).to receive(:find_by_email).and_return(existing_customer)

        # Should not interact with CustomDomain for existing accounts
        expect(Onetime::CustomDomain).not_to receive(:load_by_display_domain)

        logic.raise_concerns
        logic.process
      end

      it 'takes the silent-success branch with no email for a verified account' do
        allow(Onetime::Customer).to receive(:find_by_email).and_return(existing_customer)

        expect(logic).not_to receive(:send_verification_email)

        logic.raise_concerns
        logic.process
      end

      context 'when the existing account is unverified' do
        # Regression: verified is stored as the STRING 'false', which is
        # truthy in Ruby. `if @cust.verified` silently skipped the resend
        # branch; `verified?` must be used. See registration.rb behavior
        # table: "No-autoverify + existing unverified → Yes (resent)".
        let(:existing_customer) do
          instance_double(
            Onetime::Customer,
            objid: 'existing-cust-123',
            extid: 'existing-cust-123',
            obscure_email: 'e***g@example.com',
            role: 'customer',
            verified: 'false',
            account_verified?: false, mailbox_verified?: false,
            hash_passphrase: nil
          )
        end

        it 'resends the verification email' do
          allow(Onetime::Customer).to receive(:find_by_email).and_return(existing_customer)
          # Stub the cooldown claim: the real implementation writes a 300s
          # NX key to Redis keyed on the fixed objid above, which would make
          # this example fail on any re-run inside the window. The cooldown
          # itself is covered by the integration specs.
          allow(logic).to receive(:claim_verification_resend_slot?).and_return(true)

          expect(logic).to receive(:send_verification_email)

          logic.raise_concerns
          logic.process
        end
      end
    end
  end

  describe 'integration with SignupValidation' do
    # These tests verify the contract between CreateAccount and SignupValidation

    it 'passes display_domain from metadata to validation' do
      metadata[:display_domain] = 'test.example.com'
      logic = described_class.new(strategy_result, params)

      expect(Onetime::SignupValidation).to receive(:valid_signup_email?)
        .with(email, display_domain: 'test.example.com', custom_domain_lookup: nil, domain_strategy: nil)
        .and_return(true)

      allow(Onetime::Customer).to receive(:find_by_email).and_return(nil)
      logic.raise_concerns
    end

    it 'uses nil display_domain when metadata is empty' do
      metadata.clear
      logic = described_class.new(strategy_result, params)

      expect(Onetime::SignupValidation).to receive(:valid_signup_email?)
        .with(email, display_domain: nil, custom_domain_lookup: nil, domain_strategy: nil)
        .and_return(true)

      allow(Onetime::Customer).to receive(:find_by_email).and_return(nil)
      logic.raise_concerns
    end
  end
end

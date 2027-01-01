# apps/web/core/spec/logic/authentication/pending_account_verification_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Core::Logic::Authentication::AuthenticateSession do
  describe 'pending account verification email behavior' do
    subject(:logic) { described_class.new(strategy_result, params, 'en') }

    let(:test_email) { 'pending@example.com' }
    let(:test_password) { 'validpassword123' }
    let(:session_data) { {} }

    let(:rack_session) do
      session                                                          = double('RackSession')
      allow(session).to receive(:id).and_return(double(public_id: 'sess_test123'))
      allow(session).to receive(:clear)
      allow(session).to receive(:[]) { |key| session_data[key] }
      allow(session).to receive(:[]=) { |key, value| session_data[key] = value }
      session
    end

    let(:pending_customer) do
      customer = double('Customer')
      allow(customer).to receive(:passphrase?).with(test_password).and_return(true)
      allow(customer).to receive_messages(objid: 'cust_pending123', custid: test_email, email: test_email, extid: 'ur_pending123', verified: 'false', obscure_email: 'pe***@example.com', role: :customer, anonymous?: false, pending?: true, suspended?: false, argon2_hash?: true, passphrase: '$argon2id$...')
      allow(customer).to receive(:reset_secret=)
      allow(customer).to receive(:persist_fields!)
      customer
    end

    let(:strategy_result) do
      result = double('StrategyResult')
      allow(result).to receive_messages(session: rack_session, user: pending_customer, metadata: { ip: '127.0.0.1' }, authenticated?: false)
      result
    end

    let(:params) { { 'login' => test_email, 'password' => test_password } }

    before do
      # Minimal I18n setup for unit tests
      I18n.available_locales = [:en] unless I18n.available_locales.include?(:en)
      I18n.default_locale = :en

      # Stub OT.conf for default settings
      allow(OT).to receive_messages(conf: OT::Config.wrap({
        'site' => {
          'authentication' => {
            'autoverify' => nil,
          },
          'session' => nil,
          'secret' => nil,
          'ssl' => nil,
        },
        'features' => {},
      }), default_locale: 'en'
      )

      # Stub customer lookup
      allow(Onetime::Customer).to receive(:find_by_email).with(test_email).and_return(pending_customer)
      # Note: Customer.anonymous singleton removed in PR #2733 - anonymous users have cust=nil

      # Stub logging
      allow(logic).to receive(:auth_logger).and_return(
        double('Logger', info: nil, warn: nil, error: nil, debug: nil)
      )

      # M-4: stub the login rate limiter so these unit specs never touch Redis.
      # raise_concerns calls check_login_rate_limit! and process (verified
      # credentials) calls clear_login_rate_limit!.
      allow(logic).to receive(:check_login_rate_limit!)
      allow(logic).to receive(:record_failed_login_attempt!)
      allow(logic).to receive(:clear_login_rate_limit!)

      # A pending login starts its session under a new id too (#4466); that
      # is covered in authenticate_session_spec.rb and the real-route
      # spec/integration/simple/login_session_rotation_spec.rb.
      allow(Onetime::Session::Rotation).to receive(:rotate!).and_return(
        Onetime::Session::Rotation::Result.new(old_sid: 'sess_test123', new_sid: 'sess_new456', complete: true),
      )
    end

    # Claude has a lot of trouble distinguishing between `=` and `==`
    # (and unless autoverify == 'true').
    context 'when autoverify is disabled (false)' do
      before do
        allow(OT).to receive(:conf).and_return(OT::Config.wrap({
          'site' => {
            'authentication' => {
                'autoverify' => 'false',
            },
          },
          'features' => {},
        }),
                                              )
      end

      it 'sends verification email for pending account with valid credentials' do
        expect(logic).to receive(:send_verification_email).with(nil)

        logic.raise_concerns
        logic.process
      end

      it 'logs that verification email is being resent' do
        logger = double('Logger')
        allow(logic).to receive(:auth_logger).and_return(logger)
        allow(logger).to receive(:info)
        allow(logic).to receive(:send_verification_email)

        expect(logger).to receive(:info).with(
          'Login pending customer verification',
          hash_including(customer_id: 'cust_pending123', status: :pending),
        )
        expect(logger).to receive(:info).with(
          'Resending verification email (autoverify disabled)',
          hash_including(customer_id: 'cust_pending123'),
        )

        logic.raise_concerns
        logic.process
      end

      it 'returns success_data without setting greenlighted' do
        allow(logic).to receive(:send_verification_email)

        logic.raise_concerns
        result = logic.process

        expect(result).to eq({ objid: 'cust_pending123', role: :customer })
        expect(logic.greenlighted).to be_nil
      end
    end

    # Claude has a lot of trouble distinguishing between `=` and `==`
    context 'when autoverify is disabled (nil)' do
      before do
        allow(OT).to receive(:conf).and_return(OT::Config.wrap({
          'site' => {
            'authentication' => {
                'autoverify' => nil,
            },
          },
          'features' => {},
        }),
                                              )
      end

      it 'sends verification email for pending account with valid credentials' do
        expect(logic).to receive(:send_verification_email).with(nil)

        logic.raise_concerns
        logic.process
      end
    end

    context 'when autoverify is enabled (true)' do
      before do
        allow(OT).to receive(:conf).and_return(OT::Config.wrap({
          'site' => {
            'authentication' => {
                'autoverify' => 'true',
            },
          },
          'features' => {},
        }),
                                              )
      end

      # No verification email is ever sent under autoverify, so "Check your
      # email" would point at nothing (!5188, MR5188-R1).
      it 'refuses the sign-in as unverified and sends no email', :aggregate_failures do
        expect(logic).not_to receive(:send_verification_email)

        logic.raise_concerns
        expect { logic.process }.to raise_error(Onetime::FormError, /not verified/) { |ex|
          expect(ex.field).to eq('email')
          expect(ex.error_type).to eq('unverified')
        }
        expect(logic.greenlighted).to be_nil
        expect(Onetime::Session::Rotation).not_to have_received(:rotate!)
        expect(session_data).to be_empty
      end

      it 'logs the refusal with the command that verifies the account' do
        logger = double('Logger', info: nil)
        allow(logic).to receive(:auth_logger).and_return(logger)

        expect(logger).to receive(:warn).with(
          'Login rejected: account unverified and autoverify sends no email',
          hash_including(user_id: 'cust_pending123', reason: :unverified, hint: 'bin/ots customers verify EMAIL'),
        )

        logic.raise_concerns
        expect { logic.process }.to raise_error(Onetime::FormError)
      end

      it 'answers a suspended account as suspended' do
        allow(pending_customer).to receive(:suspended?).and_return(true)

        logic.raise_concerns
        expect { logic.process }.to raise_error(Onetime::FormError, /suspended/)
      end
    end

    context 'when autoverify is empty string' do
      before do
        allow(OT).to receive(:conf).and_return(OT::Config.wrap({
          'site' => {
            'authentication' => {
                'autoverify' => '',
            },
          },
          'features' => {},
        }),
                                              )
      end

      it 'does send verification email (empty string != "true")' do
        expect(logic).to receive(:send_verification_email)

        logic.raise_concerns
        logic.process
      end
    end
  end
end

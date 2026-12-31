# spec/unit/onetime/mail/delivery/smtp_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/mail'
require 'onetime/mail/delivery/smtp'

RSpec.describe Onetime::Mail::Delivery::SMTP do
  let(:config) { { 'host' => 'localhost', 'port' => 2525 } }
  let(:smtp) { described_class.new(config) }
  let(:email) do
    {
      to: 'recipient@example.com',
      from: 'sender@example.com',
      subject: 'Test email',
      text_body: 'Hello, world',
    }
  end

  # Stub out the actual SMTP delivery so we can test error handling
  # without needing a real SMTP server
  before do
    allow(smtp).to receive(:deliver_with_settings).and_return(true)
    allow(smtp).to receive(:log_delivery)
    allow(smtp).to receive(:log_error)
  end

  describe '#deliver error classification' do
    context 'when a transient error occurs' do
      described_class::TRANSIENT_ERRORS.each do |error_class|
        it "wraps #{error_class} as a transient DeliveryError" do
          allow(smtp).to receive(:deliver_with_settings)
            .and_raise(error_class, 'connection failed')

          expect { smtp.deliver(email) }
            .to raise_error(Onetime::Mail::DeliveryError) do |err|
              expect(err.transient?).to be true
              expect(err.original_error).to be_a(error_class)
              expect(err.message).to include('SMTP delivery error')
            end
        end
      end

      it 'produces DeliveryError with transient?=true for Errno::ECONNREFUSED' do
        allow(smtp).to receive(:deliver_with_settings)
          .and_raise(Errno::ECONNREFUSED, 'Connection refused')

        expect { smtp.deliver(email) }
          .to raise_error(Onetime::Mail::DeliveryError) do |err|
            expect(err.transient?).to be true
          end
      end
    end

    context 'when a fatal error occurs' do
      # Net::SMTPAuthenticationError is handled specially in perform_delivery:
      # it triggers handle_auth_failure (retry without auth) before reaching
      # Base's error handler. Test it separately below.
      fatal_errors_without_auth = described_class::FATAL_ERRORS - [Net::SMTPAuthenticationError]

      fatal_errors_without_auth.each do |error_class|
        it "wraps #{error_class} as a non-transient DeliveryError" do
          allow(smtp).to receive(:deliver_with_settings)
            .and_raise(error_class, '550 mailbox not found')

          expect { smtp.deliver(email) }
            .to raise_error(Onetime::Mail::DeliveryError) do |err|
              expect(err.transient?).to be false
              expect(err.original_error).to be_a(error_class)
              expect(err.message).to include('SMTP delivery error')
            end
        end
      end

      it 'produces DeliveryError with transient?=false for Net::SMTPFatalError' do
        allow(smtp).to receive(:deliver_with_settings)
          .and_raise(Net::SMTPFatalError, '550 permanent rejection')

        expect { smtp.deliver(email) }
          .to raise_error(Onetime::Mail::DeliveryError) do |err|
            expect(err.transient?).to be false
          end
      end

      it 'raises auth error as non-transient DeliveryError without fallback flag' do
        allow(smtp).to receive(:deliver_with_settings)
          .and_raise(Net::SMTPAuthenticationError, '535 bad credentials')

        expect { smtp.deliver(email) }
          .to raise_error(Onetime::Mail::DeliveryError) do |err|
            expect(err.transient?).to be false
            expect(err.original_error).to be_a(Net::SMTPAuthenticationError)
          end
      end

      context 'with allow_unauthenticated_fallback enabled' do
        let(:config) { { 'host' => 'localhost', 'port' => 2525, 'allow_unauthenticated_fallback' => true } }

        it 'succeeds when auth fails but no-auth retry works' do
          call_count = 0
          allow(smtp).to receive(:deliver_with_settings) do
            call_count += 1
            raise Net::SMTPAuthenticationError, '535 bad credentials' if call_count == 1
          end
          allow(smtp).to receive(:handle_auth_failure).and_return(true)

          expect { smtp.deliver(email) }.not_to raise_error
        end

        it 'wraps fallback failure as non-transient DeliveryError' do
          allow(smtp).to receive(:deliver_with_settings)
            .and_raise(Net::SMTPAuthenticationError, '535 bad credentials')
          allow(smtp).to receive(:handle_auth_failure)
            .and_raise(Net::SMTPFatalError, '550 rejected on retry')

          expect { smtp.deliver(email) }
            .to raise_error(Onetime::Mail::DeliveryError) do |err|
              expect(err.transient?).to be false
              expect(err.original_error).to be_a(Net::SMTPFatalError)
            end
        end
      end
    end

    context 'when a generic StandardError occurs' do
      it 'wraps as a non-transient DeliveryError' do
        allow(smtp).to receive(:deliver_with_settings)
          .and_raise(StandardError, 'unexpected error')

        expect { smtp.deliver(email) }
          .to raise_error(Onetime::Mail::DeliveryError) do |err|
            expect(err.transient?).to be false
            expect(err.original_error).to be_a(StandardError)
            expect(err.message).to include('SMTP delivery error')
          end
      end
    end

    context 'when a DeliveryError is already raised' do
      it 'passes through without double-wrapping' do
        original = Onetime::Mail::DeliveryError.new(
          'already wrapped',
          original_error: RuntimeError.new('inner'),
          transient: true
        )

        allow(smtp).to receive(:deliver_with_settings)
          .and_raise(original)

        expect { smtp.deliver(email) }
          .to raise_error(Onetime::Mail::DeliveryError) do |err|
            expect(err).to equal(original)
            expect(err.transient?).to be true
            expect(err.message).to eq('already wrapped')
          end
      end
    end

    context 'original_error preservation' do
      it 'preserves the original error on transient DeliveryError' do
        original_error = Errno::ETIMEDOUT.new('timed out')
        allow(smtp).to receive(:deliver_with_settings)
          .and_raise(original_error)

        expect { smtp.deliver(email) }
          .to raise_error(Onetime::Mail::DeliveryError) do |err|
            expect(err.original_error).to be_a(Errno::ETIMEDOUT)
            expect(err.original_error.message).to include('timed out')
          end
      end

      it 'preserves the original error on fatal DeliveryError' do
        original_error = Net::SMTPFatalError.new('550 mailbox not found')
        allow(smtp).to receive(:deliver_with_settings)
          .and_raise(original_error)

        expect { smtp.deliver(email) }
          .to raise_error(Onetime::Mail::DeliveryError) do |err|
            expect(err.original_error).to be_a(Net::SMTPFatalError)
            expect(err.original_error.message).to include('550 mailbox not found')
          end
      end
    end
  end

  describe 'TRANSIENT_ERRORS' do
    it 'is a frozen array' do
      expect(described_class::TRANSIENT_ERRORS).to be_frozen
    end

    it 'includes network-related error classes' do
      expect(described_class::TRANSIENT_ERRORS).to include(
        Errno::ECONNREFUSED,
        Errno::ECONNRESET,
        Errno::ETIMEDOUT,
        Net::OpenTimeout,
        Net::ReadTimeout,
        SocketError
      )
    end
  end

  describe 'FATAL_ERRORS' do
    it 'is a frozen array' do
      expect(described_class::FATAL_ERRORS).to be_frozen
    end

    it 'includes SMTP protocol error classes' do
      expect(described_class::FATAL_ERRORS).to include(
        Net::SMTPAuthenticationError,
        Net::SMTPFatalError,
        Net::SMTPSyntaxError
      )
    end
  end

  describe '#smtp_settings' do
    context 'when implicit TLS is enabled' do
      let(:config) do
        { 'host' => 'smtp.example.com', 'port' => 465, 'tls' => true, 'ssl' => true }
      end

      it 'uses implicit TLS without attempting STARTTLS' do
        settings = smtp.send(:smtp_settings)

        expect(settings).to include(ssl: true, enable_starttls_auto: false)
      end
    end

    context 'when SMTP_SSL is enabled in the environment' do
      it 'enables implicit TLS without attempting STARTTLS' do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('SMTP_SSL', nil).and_return('true')

        settings = smtp.send(:smtp_settings)

        expect(settings).to include(ssl: true, enable_starttls_auto: false)
      end
    end

    context 'when implicit TLS is not configured' do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('SMTP_SSL', nil).and_return(nil)
        allow(ENV).to receive(:[]).with('SMTP_TLS').and_return(nil)
      end

      it 'leaves implicit TLS off and keeps STARTTLS enabled by default' do
        settings = smtp.send(:smtp_settings)

        expect(settings).not_to have_key(:ssl)
        expect(settings).to include(enable_starttls_auto: true)
      end

      it 'follows the tls setting for STARTTLS' do
        smtp = described_class.new(config.merge('tls' => false))

        settings = smtp.send(:smtp_settings)

        expect(settings).not_to have_key(:ssl)
        expect(settings).to include(enable_starttls_auto: false)
      end
    end

    context 'when the config disables implicit TLS but SMTP_SSL is set' do
      let(:config) { { 'host' => 'smtp.example.com', 'port' => 587, 'ssl' => false } }

      it 'lets the config value win over the environment' do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('SMTP_SSL', nil).and_return('true')
        allow(ENV).to receive(:[]).with('SMTP_TLS').and_return(nil)

        settings = smtp.send(:smtp_settings)

        expect(settings).not_to have_key(:ssl)
        expect(settings).to include(enable_starttls_auto: true)
      end
    end

    # Regression: #4977. SMTP_PORT=465 with SMTP_TLS=true tried STARTTLS on a
    # port that only speaks implicit TLS, and every send timed out.
    context 'when the port is 465' do
      let(:config) { { 'host' => 'smtp.example.com', 'port' => 465, 'tls' => true } }
      let(:smtp_ssl_env) { nil }

      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('SMTP_SSL', nil).and_return(smtp_ssl_env)
      end

      it 'uses implicit TLS when the ssl setting is unset' do
        expect(smtp.send(:smtp_settings)).to include(ssl: true, enable_starttls_auto: false)
      end

      it 'accepts the port as a string' do
        smtp = described_class.new(config.merge('port' => '465'))

        expect(smtp.send(:smtp_settings)).to include(ssl: true, enable_starttls_auto: false)
      end

      it 'treats a blank ssl setting as unset' do
        smtp = described_class.new(config.merge('ssl' => ''))

        expect(smtp.send(:smtp_settings)).to include(ssl: true, enable_starttls_auto: false)
      end

      it 'keeps STARTTLS when the config disables implicit TLS' do
        smtp     = described_class.new(config.merge('ssl' => false))
        settings = smtp.send(:smtp_settings)

        expect(settings).not_to have_key(:ssl)
        expect(settings).to include(enable_starttls_auto: true)
      end

      context 'when SMTP_SSL is false in the environment' do
        let(:smtp_ssl_env) { 'false' }

        it 'keeps STARTTLS' do
          settings = smtp.send(:smtp_settings)

          expect(settings).not_to have_key(:ssl)
          expect(settings).to include(enable_starttls_auto: true)
        end
      end
    end

    context 'with other spellings of an enabled value' do
      [true, 'true', 'TRUE', 1, '1', 'yes', 'on'].each do |value|
        it "enables implicit TLS for #{value.inspect}" do
          smtp = described_class.new(config.merge('ssl' => value))

          expect(smtp.send(:smtp_settings)).to include(ssl: true, enable_starttls_auto: false)
        end
      end

      [false, 'false', 0, '', 'enabled'].each do |value|
        it "leaves implicit TLS off for #{value.inspect}" do
          smtp = described_class.new(config.merge('ssl' => value))

          expect(smtp.send(:smtp_settings)).not_to have_key(:ssl)
        end
      end
    end

    # Regression: #4889. The auth setting (config 'auth', ENV SMTP_AUTH) was
    # never read and every authenticated session used AUTH PLAIN, so servers
    # that accept only AUTH LOGIN rejected delivery with 504 5.7.4.
    describe 'authentication' do
      let(:credentials) { { 'username' => 'smtp-user', 'password' => 'smtp-pass' } }
      let(:smtp_auth_env) { nil }

      before do
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('SMTP_AUTH', nil).and_return(smtp_auth_env)
        allow(ENV).to receive(:fetch).with('SMTP_USERNAME', nil).and_return(nil)
        allow(ENV).to receive(:fetch).with('SMTP_PASSWORD', nil).and_return(nil)
      end

      def settings_for(extra)
        described_class.new(config.merge(extra)).send(:smtp_settings)
      end

      it 'defaults to PLAIN when no auth method is configured' do
        expect(settings_for(credentials)).to include(
          user_name: 'smtp-user', password: 'smtp-pass', authentication: :plain
        )
      end

      it 'defaults to PLAIN when the auth setting is blank' do
        expect(settings_for(credentials.merge('auth' => '  '))).to include(authentication: :plain)
      end

      {
        'login' => :login,
        'LOGIN' => :login,
        ' login ' => :login,
        :login => :login,
        'plain' => :plain,
        'cram_md5' => :cram_md5,
        'CRAM-MD5' => :cram_md5,
      }.each do |value, authtype|
        it "uses #{authtype.inspect} for auth #{value.inspect}" do
          expect(settings_for(credentials.merge('auth' => value))).to include(authentication: authtype)
        end
      end

      context 'when SMTP_AUTH is set in the environment' do
        let(:smtp_auth_env) { 'login' }

        it 'uses it when the config has no auth value' do
          expect(settings_for(credentials)).to include(authentication: :login)
        end

        it 'lets the config value win over the environment' do
          expect(settings_for(credentials.merge('auth' => 'cram_md5'))).to include(authentication: :cram_md5)
        end
      end

      it 'omits authentication when no credentials are configured' do
        settings = settings_for('auth' => 'login')

        expect(settings).not_to include(:user_name, :password, :authentication)
      end

      it 'omits authentication when the password is blank' do
        settings = settings_for(credentials.merge('password' => ''))

        expect(settings).not_to include(:user_name, :password, :authentication)
      end

      it 'rejects an unsupported auth method when the backend is built' do
        expect { described_class.new(config.merge(credentials).merge('auth' => 'ntlm')) }
          .to raise_error(ArgumentError, /Unsupported SMTP auth method "ntlm".*plain, login, cram_md5/)
      end

      it 'does not fall back to PLAIN for an unsupported auth method' do
        expect { described_class.new(config.merge(credentials).merge('auth' => false)) }
          .to raise_error(ArgumentError, /Unsupported SMTP auth method "false"/)
      end

      it 'ignores the auth setting when no credentials are configured' do
        expect { described_class.new(config.merge('auth' => 'ntlm')) }.not_to raise_error
      end

      it 'names the rejected mechanism when the server refuses AUTH' do
        backend = described_class.new(config.merge(credentials).merge('auth' => 'cram_md5'))
        allow(backend).to receive(:deliver_with_settings)
          .and_raise(Net::SMTPAuthenticationError, '504 5.7.4 Unrecognized authentication type')
        allow(backend).to receive(:log_delivery)
        allow(backend).to receive(:log_error)
        allow(OT).to receive(:info)

        expect { backend.deliver(email) }.to raise_error(Onetime::Mail::DeliveryError)
        expect(OT).to have_received(:info).with(/Server rejected AUTH CRAM-MD5 \(SMTP_AUTH\): 504 5\.7\.4/)
      end
    end
  end

  # The mail gem hands settings[:authentication] to Net::SMTP#start. Every
  # authtype resolve_authentication can return must name an authenticator
  # Net::SMTP implements, or delivery fails before AUTH is sent.
  describe 'AUTH_METHODS' do
    it 'maps only to authtypes Net::SMTP implements' do
      described_class::AUTH_METHODS.each_value do |authtype|
        expect(Net::SMTP::Authenticator.auth_class(authtype)).not_to be_nil
      end
    end

    it 'includes the default' do
      expect(described_class::AUTH_METHODS.values).to include(described_class::DEFAULT_AUTH_METHOD)
    end
  end

  # A missing host is a property of the install, not of the message, so it
  # must not be an ArgumentError: EmailWorker reads ArgumentError as a
  # malformed message and dead-letters it.
  describe '#validate_config!' do
    before do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with('SMTP_HOST', nil).and_return(nil)
    end

    [nil, ''].each do |host|
      it "raises ConfigurationError naming smtp when the host is #{host.inspect}" do
        expect { described_class.new('host' => host) }
          .to raise_error(Onetime::Mail::ConfigurationError, 'SMTP host must be configured') do |err|
            expect(err.provider).to eq('smtp')
            expect(err).not_to be_a(ArgumentError)
            expect(err).not_to be_a(Onetime::Mail::DeliveryError)
          end
      end
    end

    it 'accepts the host from SMTP_HOST' do
      allow(ENV).to receive(:fetch).with('SMTP_HOST', nil).and_return('smtp.example.com')

      expect { described_class.new({}) }.not_to raise_error
    end
  end

  # The mail gem splits a recipient at commas and decodes encoded words in it,
  # so one string can address several people.
  describe '#deliver with a recipient that is not one mailbox' do
    let(:sent) { [] }

    before do
      allow(smtp).to receive(:deliver_with_settings) { |message, _| sent << message.smtp_envelope_to }
    end

    {
      'a list' => 'first,second@example.com',
      'a list of full addresses' => 'first@example.org, second@example.com',
      'a group' => 'team:first@example.org;',
      'an encoded address' => 'first=?utf-8?q?=40example.org=2cx?=@example.com',
      'an encoded address in base64' => 'first=?utf-8?b?QGV4YW1wbGUub3JnLHg=?=@example.com',
      'an encoded address inside a list' => 'a,=?utf-8?q?first=40example.org?=,b@example.com',
      'an encoded display name' => '=?utf-8?q?first=40example.org=2c?= <second@example.com>',
      'a display name with an address before it' => 'first@example.org, Name <second@example.com>',
      'an open comment in a display name' => '( <first@example.com>',
      'a comment' => 'first(note)@example.com',
      'a line break' => "first@example.com\r\nBcc: second@example.org",
      'invalid bytes' => "fir\xFFst@example.com",
      'no domain' => 'first',
    }.each do |label, to|
      it "refuses #{label}" do
        expect { smtp.deliver(email.merge(to: to)) }
          .to raise_error(Onetime::Mail::DeliveryError, /not a single email address/) { |err|
            expect(err.transient?).to be false
          }
        expect(sent).to be_empty
      end
    end

    {
      'recipient@example.com' => 'recipient@example.com',
      ' recipient@example.com ' => 'recipient@example.com',
      "o'brien+tag@example.com" => "o'brien+tag@example.com",
      'josé@example.com' => 'josé@example.com',
      'dev@localhost' => 'dev@localhost',
      'Jane Doe <jane@example.com>' => 'jane@example.com',
      '"Doe, Jane" <jane@example.com>' => 'jane@example.com',
    }.each do |to, mailbox|
      it "sends to #{to.inspect}" do
        smtp.deliver(email.merge(to: to))
        expect(sent).to eq([[mailbox]])
      end
    end
  end
end

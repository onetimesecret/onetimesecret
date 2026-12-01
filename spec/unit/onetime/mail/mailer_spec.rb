# spec/unit/onetime/mail/mailer_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'climate_control'
require 'onetime/mail'

RSpec.describe Onetime::Mail::Mailer do
  after { described_class.reset! }

  describe '.determine_provider (auto-detection)' do
    subject { described_class.send(:determine_provider) }

    before do
      stub_emailer_config(config)
      # Prevent RACK_ENV=test from short-circuiting auto-detection
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('RACK_ENV').and_return('development')
    end

    context 'when explicit mode is set' do
      let(:config) { { 'mode' => 'smtp', 'host' => 'mail.example.com' } }

      it 'uses the explicit mode' do
        expect(subject).to eq('smtp')
      end
    end

    context 'when no mode is set and region + user present' do
      let(:config) { { 'region' => 'us-east-1', 'user' => 'AKID' } }

      it 'auto-detects SES' do
        expect(subject).to eq('ses')
      end
    end

    context 'when no mode is set and sendgrid_api_key present' do
      let(:config) { { 'sendgrid_api_key' => 'SG.test' } }

      it 'auto-detects SendGrid' do
        expect(subject).to eq('sendgrid')
      end
    end

    context 'when no mode is set and smtp2go_api_key present' do
      let(:config) { { 'smtp2go_api_key' => 'api-test' } }

      it 'auto-detects SMTP2GO' do
        expect(subject).to eq('smtp2go')
      end
    end

    context 'when no mode is set and host present' do
      let(:config) { { 'host' => 'smtp.example.com' } }

      it 'auto-detects SMTP' do
        expect(subject).to eq('smtp')
      end
    end

    context 'when no mode and no config hints' do
      let(:config) { {} }

      it 'falls back to logger' do
        expect(subject).to eq('logger')
      end
    end

    context 'when RACK_ENV is test and no mode set' do
      let(:config) { {} }

      it 'returns logger regardless of config hints' do
        allow(ENV).to receive(:[]).with('RACK_ENV').and_return('test')
        expect(subject).to eq('logger')
      end
    end
  end

  # ==========================================================================
  # Sender Config (per-domain email identity) Tests
  # ==========================================================================
  # These tests verify that Mailer correctly uses sender_config when provided,
  # falling back to global defaults when config is nil, not enabled, or not
  # verified.
  # ==========================================================================

  describe '.backend_provider' do
    before { stub_emailer_config({ 'mode' => mode }) }

    %w[smtp ses mailkube logger disabled none].each do |name|
      context "with mode #{name}" do
        let(:mode) { name }

        it 'is the configured transport' do
          expect(described_class.backend_provider).to eq(name)
        end
      end
    end

    context 'with a mode that names no transport' do
      let(:mode) { 'carrier-pigeon' }

      it "is 'logger', the backend the mailer falls back to" do
        allow(Onetime::Mail::Delivery::Logger).to receive(:output).and_return(StringIO.new)

        expect(described_class.backend_provider).to eq('logger')
        expect(described_class.determine_provider).to eq('carrier-pigeon')
        expect(described_class.delivery_backend).to be_a(Onetime::Mail::Delivery::Logger)
      end
    end

    # A quoted value in a config file keeps its whitespace; the YAML default
    # for EMAILER_MODE is unquoted, so YAML strips it there.
    context 'with a mode in mixed case and padded with whitespace' do
      let(:mode) { ' SMTP ' }

      it 'is the canonical provider name' do
        expect(described_class.determine_provider).to eq('smtp')
        expect(described_class.backend_provider).to eq('smtp')
      end
    end

    context "with 'disabled' padded with whitespace" do
      let(:mode) { " disabled\n" }

      it 'is the disabled transport, not the logger fallback' do
        expect(described_class.backend_provider).to eq('disabled')
      end
    end

    context 'when given a name that differs only in case or whitespace' do
      let(:mode) { 'smtp' }

      it 'is the canonical provider name' do
        expect(described_class.backend_provider(' Ses ')).to eq('ses')
      end
    end
  end

  describe '.delivery_backend with mode mailkube' do
    around do |example|
      ClimateControl.modify(MAILKUBE_API_KEY: 'mk_test-key') { example.run }
    end

    before do
      stub_emailer_config({ 'mode' => 'mailkube', 'pass' => 'smtp-password' })
      allow(described_class).to receive(:log_info)
      described_class.reset!
    end

    it 'builds the Mailkube backend' do
      expect(described_class.delivery_backend).to be_a(Onetime::Mail::Delivery::Mailkube)
    end
  end

  # Building the backend reads only install configuration, so whatever
  # config-shaped error it raises reaches callers as ConfigurationError,
  # never as the ArgumentError EmailWorker reads as a malformed message.
  describe '.delivery_backend with a configuration it cannot be built from' do
    let(:emailer) { { 'mode' => 'smtp', 'host' => nil } }

    before do
      stub_emailer_config(emailer, email_providers: {})
      allow(described_class).to receive(:log_info)
      allow(described_class).to receive(:log_error)
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with('SMTP_HOST', nil).and_return(nil)
      described_class.reset!
    end

    it 'raises ConfigurationError naming the provider when the SMTP host is missing' do
      expect { described_class.delivery_backend }
        .to raise_error(Onetime::Mail::ConfigurationError, 'SMTP host must be configured') do |err|
          expect(err.provider).to eq('smtp')
        end
    end

    it 'does not log that the backend is in use' do
      expect { described_class.delivery_backend }.to raise_error(Onetime::Mail::ConfigurationError)

      expect(described_class).not_to have_received(:log_info).with(/Using smtp delivery backend/)
    end

    it 'builds the backend once the configuration works' do
      expect { described_class.delivery_backend }.to raise_error(Onetime::Mail::ConfigurationError)

      emailer['host'] = 'smtp.example.com'

      expect(described_class.delivery_backend).to be_a(Onetime::Mail::Delivery::SMTP)
    end

    # e.g. a backend check that still raises ArgumentError (an unsupported
    # SMTP_AUTH, onetimesecret/onetimesecret#4890)
    it 'reports an ArgumentError from the backend constructor as ConfigurationError' do
      emailer['host'] = 'smtp.example.com'
      allow(Onetime::Mail::Delivery::SMTP).to receive(:new)
        .and_raise(ArgumentError, 'Unsupported SMTP auth method "ntlm" (SMTP_AUTH)')

      expect { described_class.delivery_backend }
        .to raise_error(Onetime::Mail::ConfigurationError, /Unsupported SMTP auth method "ntlm"/) do |err|
          expect(err.provider).to eq('smtp')
          expect(err.cause).to be_a(ArgumentError)
        end
    end

    # The same case without the stub: Delivery::SMTP#validate_config! rejects
    # the SMTP_AUTH value with ArgumentError (#4890), and
    # create_delivery_backend reports it as ConfigurationError, so the worker
    # pauses and requeues the message instead of dead-lettering it.
    it 'reports an unsupported SMTP_AUTH from the SMTP backend as ConfigurationError' do
      emailer.replace('mode' => 'smtp', 'host' => 'smtp.example.com', 'user' => 'smtp-user', 'pass' => 'smtp-pass')
      allow(ENV).to receive(:fetch).with('SMTP_AUTH', nil).and_return('ntlm')

      expect { described_class.delivery_backend }
        .to raise_error(Onetime::Mail::ConfigurationError, /Unsupported SMTP auth method "ntlm" \(SMTP_AUTH\)/) do |err|
          expect(err.provider).to eq('smtp')
          expect(err.cause).to be_a(ArgumentError)
        end
    end

    it 'reports an Onetime::ConfigError from building the provider config as ConfigurationError' do
      emailer.replace('mode' => 'smtp2go', 'smtp2go_api_key' => 'api-test-key')
      stub_emailer_config(emailer, email_providers: { 'smtp2go' => { 'fastaccept' => 'sometimes' } })

      expect { described_class.delivery_backend }
        .to raise_error(Onetime::Mail::ConfigurationError, /fastaccept/) do |err|
          expect(err.provider).to eq('smtp2go')
          expect(err.cause).to be_a(Onetime::ConfigError)
        end
    end

    it 'raises ConfigurationError naming mailkube when no Mailkube API key is set' do
      emailer.replace('mode' => 'mailkube', 'pass' => '')
      allow(ENV).to receive(:fetch).with('MAILKUBE_API_KEY', nil).and_return(nil)

      expect { described_class.delivery_backend }
        .to raise_error(Onetime::Mail::ConfigurationError, 'Mailkube API key must be configured') do |err|
          expect(err.provider).to eq('mailkube')
        end
    end

    it 'leaves an error that is not config-shaped as it is' do
      emailer['host'] = 'smtp.example.com'
      allow(Onetime::Mail::Delivery::SMTP).to receive(:new).and_raise(NoMethodError, 'bug')

      expect { described_class.delivery_backend }.to raise_error(NoMethodError, 'bug')
    end
  end

  describe '.validate_delivery_config!' do
    before do
      allow(described_class).to receive(:log_info)
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with('SMTP_HOST', nil).and_return(nil)
      described_class.reset!
    end

    it 'returns the provider and does not keep the backend' do
      stub_emailer_config({ 'mode' => 'smtp', 'host' => 'smtp.example.com' })

      expect(described_class.validate_delivery_config!).to eq('smtp')
      expect(described_class.instance_variable_get(:@delivery_backend)).to be_nil
    end

    it 'raises ConfigurationError when the backend cannot be built' do
      stub_emailer_config({ 'mode' => 'smtp' })

      expect { described_class.validate_delivery_config! }.to raise_error(Onetime::Mail::ConfigurationError)
    end
  end

  describe 'sender_config support' do
    let(:global_from) { 'global@example.com' }
    let(:global_reply_to) { nil }

    let(:mock_sender_config) do
      instance_double(
        Onetime::CustomDomain::MailerConfig,
        domain_id: 'dom_test123',
        from_address: 'custom@acme.example.com',
        from_name: 'Acme Secrets',
        reply_to: 'support@acme.example.com',
        provider: 'ses',
        enabled?: true,
        verified?: true,
        api_key: 'test-api-key-ses'
      )
    end

    let(:mock_template) do
      instance_double(
        Onetime::Mail::Templates::SecretLink,
        to_email: { to: 'user@example.com', from: global_from, subject: 'Test', text_body: 'body' },
        data: { sender_email: 'sender@example.com' }
      )
    end

    let(:mock_backend) do
      instance_double(Onetime::Mail::Delivery::Logger, deliver: { status: 'logged' })
    end

    before do
      stub_emailer_config({ 'mode' => 'logger', 'from' => global_from })
      allow(described_class).to receive(:delivery_backend).and_return(mock_backend)
    end

    describe '.deliver' do
      before do
        allow(described_class).to receive(:template_class_for).and_return(Onetime::Mail::Templates::SecretLink)
        allow(Onetime::Mail::Templates::SecretLink).to receive(:new).and_return(mock_template)
        allow(described_class).to receive(:deliver_template).and_return({ status: 'logged' })
      end

      it 'passes sender_config through to deliver_template' do
        described_class.deliver(:secret_link, { recipient: 'user@example.com' }, sender_config: mock_sender_config)

        expect(described_class).to have_received(:deliver_template).with(mock_template, sender_config: mock_sender_config)
      end

      it 'passes nil sender_config when not provided' do
        described_class.deliver(:secret_link, { recipient: 'user@example.com' })

        expect(described_class).to have_received(:deliver_template).with(mock_template, sender_config: nil)
      end
    end

    describe '.deliver_template' do
      before do
        # Allow resolve_backend to be called through
        allow(described_class).to receive(:resolve_backend).and_return(mock_backend)
      end

      context 'when sender_config is enabled and verified' do
        it 'uses sender_config from_address in the email' do
          allow(mock_template).to receive(:to_email) do |from:, reply_to:|
            expect(from).to eq('custom@acme.example.com')
            { to: 'user@example.com', from: from, subject: 'Test', text_body: 'body' }
          end

          described_class.deliver_template(mock_template, sender_config: mock_sender_config)

          expect(mock_backend).to have_received(:deliver)
        end

        it 'uses sender_config reply_to in the email' do
          allow(mock_template).to receive(:to_email) do |from:, reply_to:|
            expect(reply_to).to eq('support@acme.example.com')
            { to: 'user@example.com', from: from, subject: 'Test', text_body: 'body' }
          end

          described_class.deliver_template(mock_template, sender_config: mock_sender_config)
        end
      end

      context 'when sender_config is nil' do
        it 'uses global from_address' do
          allow(mock_template).to receive(:to_email) do |from:, reply_to:|
            expect(from).to eq(global_from)
            { to: 'user@example.com', from: from, subject: 'Test', text_body: 'body' }
          end

          described_class.deliver_template(mock_template, sender_config: nil)
        end
      end

      context 'when sender_config is not verified' do
        let(:unverified_config) do
          instance_double(
            Onetime::CustomDomain::MailerConfig,
            domain_id: 'dom_unverified',
            from_address: 'custom@unverified.example.com',
            from_name: 'Unverified',
            reply_to: nil,
            provider: 'ses',
            enabled?: true,
            verified?: false,
            api_key: nil
          )
        end

        it 'falls back to global from_address' do
          allow(mock_template).to receive(:to_email) do |from:, reply_to:|
            expect(from).to eq(global_from)
            { to: 'user@example.com', from: from, subject: 'Test', text_body: 'body' }
          end

          described_class.deliver_template(mock_template, sender_config: unverified_config)
        end
      end

      context 'when sender_config is not enabled' do
        let(:disabled_config) do
          instance_double(
            Onetime::CustomDomain::MailerConfig,
            domain_id: 'dom_disabled',
            from_address: 'custom@disabled.example.com',
            from_name: 'Disabled',
            reply_to: nil,
            provider: 'ses',
            enabled?: false,
            verified?: true,
            api_key: nil
          )
        end

        it 'falls back to global from_address' do
          allow(mock_template).to receive(:to_email) do |from:, reply_to:|
            expect(from).to eq(global_from)
            { to: 'user@example.com', from: from, subject: 'Test', text_body: 'body' }
          end

          described_class.deliver_template(mock_template, sender_config: disabled_config)
        end
      end
    end

    describe '.resolve_backend' do
      it 'returns global backend when sender_config is nil' do
        result = described_class.send(:resolve_backend, nil)

        expect(result).to eq(mock_backend)
      end

      it 'returns global backend when sender_config is enabled and verified' do
        result = described_class.send(:resolve_backend, mock_sender_config)

        expect(result).to eq(mock_backend)
      end

      context 'when sender_config is not enabled' do
        let(:disabled_config) do
          instance_double(
            Onetime::CustomDomain::MailerConfig,
            domain_id: 'dom_disabled',
            enabled?: false,
            verified?: true
          )
        end

        it 'returns global backend' do
          result = described_class.send(:resolve_backend, disabled_config)

          expect(result).to eq(mock_backend)
        end
      end

      context 'when sender_config is not verified' do
        let(:unverified_config) do
          instance_double(
            Onetime::CustomDomain::MailerConfig,
            domain_id: 'dom_unverified',
            enabled?: true,
            verified?: false
          )
        end

        it 'returns global backend' do
          result = described_class.send(:resolve_backend, unverified_config)

          expect(result).to eq(mock_backend)
        end
      end
    end
  end

  describe '.provider_credentials' do
    before do
      stub_emailer_config(config)
    end

    context 'with SES config' do
      let(:config) do
        {
          'region' => 'us-east-1',
          'user' => 'AKIAEXAMPLE',
          'pass' => 'secretkey123'
        }
      end

      it 'returns SES credentials hash with string keys' do
        result = described_class.provider_credentials('ses')
        expect(result).to eq(
          'region' => 'us-east-1',
          'access_key_id' => 'AKIAEXAMPLE',
          'secret_access_key' => 'secretkey123'
        )
      end
    end

    context 'with SendGrid config' do
      let(:config) { { 'sendgrid_api_key' => 'SG.testkey' } }

      it 'returns SendGrid credentials hash with string keys' do
        result = described_class.provider_credentials('sendgrid')
        expect(result).to eq('api_key' => 'SG.testkey')
      end
    end

    context 'with unknown provider' do
      let(:config) { {} }

      it 'returns empty hash' do
        result = described_class.provider_credentials('unknown')
        expect(result).to eq({})
      end
    end

    # config.defaults.yaml renders `pass: "<%= ENV['SMTP_PASSWORD'] %>"`, so an
    # unset SMTP_PASSWORD reaches the builders as "" (truthy), not nil. The
    # provider-specific env fallbacks (SENDGRID_API_KEY, AWS_SECRET_ACCESS_KEY)
    # are documented as "first non-empty wins" and must not be shadowed by it.
    context 'when emailer.pass is rendered empty' do
      let(:env_keys) do
        %w[SENDGRID_API_KEY AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION SMTP_PASSWORD
           MAILKUBE_API_KEY MAILKUBE_USER_AGENT_SUFFIX]
      end

      around do |example|
        saved = env_keys.to_h { |key| [key, ENV.fetch(key, nil)] }
        env_keys.each { |key| ENV.delete(key) }
        example.run
      ensure
        saved.each { |key, value| value.nil? ? ENV.delete(key) : (ENV[key] = value) }
      end

      before do
        # Isolate from any email_providers.<provider> overrides.
        stub_emailer_config(config, email_providers: {})
      end

      context 'for SendGrid' do
        let(:config) { { 'mode' => 'sendgrid', 'pass' => '' } }

        it 'falls through to SENDGRID_API_KEY' do
          ENV['SENDGRID_API_KEY'] = 'SG.from-env'

          expect(described_class.provider_credentials('sendgrid')).to eq('api_key' => 'SG.from-env')
        end

        it 'reports the key as absent rather than empty when nothing is set' do
          expect(described_class.provider_credentials('sendgrid')).to eq('api_key' => nil)
        end
      end

      context 'for Mailkube' do
        let(:config) { { 'mode' => 'mailkube', 'pass' => '' } }

        it 'reads MAILKUBE_API_KEY' do
          ENV['MAILKUBE_API_KEY'] = 'mk_from-env'

          expect(described_class.provider_credentials('mailkube')).to eq('api_key' => 'mk_from-env')
        end

        it 'passes MAILKUBE_USER_AGENT_SUFFIX as the user_agent_suffix' do
          ENV['MAILKUBE_API_KEY']           = 'mk_from-env'
          ENV['MAILKUBE_USER_AGENT_SUFFIX'] = 'acme-ots/2.0'

          expect(described_class.provider_credentials('mailkube'))
            .to eq('api_key' => 'mk_from-env', 'user_agent_suffix' => 'acme-ots/2.0')
        end

        it 'returns no credentials when nothing is set' do
          expect(described_class.provider_credentials('mailkube')).to eq({})
        end

        it 'returns no credentials without a key, even with MAILKUBE_USER_AGENT_SUFFIX set' do
          ENV['MAILKUBE_USER_AGENT_SUFFIX'] = 'acme-ots/2.0'

          expect(described_class.provider_credentials('mailkube')).to eq({})
        end
      end

      context 'for Mailkube with emailer.pass set' do
        let(:config) { { 'mode' => 'mailkube', 'pass' => 'smtp-password' } }

        it 'uses the dedicated Mailkube key even when an SMTP password is configured' do
          ENV['MAILKUBE_API_KEY'] = 'mk_from-env'

          expect(described_class.provider_credentials('mailkube')).to eq('api_key' => 'mk_from-env')
        end

        it 'does not use the SMTP password when the Mailkube key is missing' do
          expect(described_class.provider_credentials('mailkube')).to eq({})
        end
      end

      context 'for SES' do
        let(:config) { { 'mode' => 'ses', 'region' => 'smtp', 'user' => nil, 'pass' => '' } }

        it 'falls through to the AWS_* environment variables' do
          ENV['AWS_ACCESS_KEY_ID']     = 'AKIAFROMENV'
          ENV['AWS_SECRET_ACCESS_KEY'] = 'secret-from-env'
          ENV['AWS_REGION']            = 'eu-west-1'

          expect(described_class.provider_credentials('ses')).to eq(
            'region' => 'eu-west-1',
            'access_key_id' => 'AKIAFROMENV',
            'secret_access_key' => 'secret-from-env',
          )
        end

        it "does not pass the 'smtp' placeholder region to the SES client" do
          expect(described_class.provider_credentials('ses')['region']).to be_nil
        end
      end

      context 'for SES with an explicit EMAILER_REGION' do
        let(:config) { { 'mode' => 'ses', 'region' => 'us-west-2', 'user' => 'AKIAEXAMPLE', 'pass' => 'configured' } }

        it 'prefers the configured region and credentials over the environment' do
          ENV['AWS_REGION']            = 'eu-west-1'
          ENV['AWS_SECRET_ACCESS_KEY'] = 'secret-from-env'

          expect(described_class.provider_credentials('ses')).to eq(
            'region' => 'us-west-2',
            'access_key_id' => 'AKIAEXAMPLE',
            'secret_access_key' => 'configured',
          )
        end
      end

      context 'for SMTP' do
        let(:config) { { 'mode' => 'smtp', 'host' => 'smtp.example.com', 'user' => 'mailer', 'pass' => '' } }

        it 'reports no password instead of an empty string' do
          expect(described_class.provider_credentials('smtp')).to include(
            'host' => 'smtp.example.com',
            'username' => 'mailer',
            'password' => nil,
          )
        end
      end
    end

    # #4889: the auth setting reaches Delivery::SMTP, which validates it.
    context 'with the SMTP auth setting' do
      let(:smtp_auth_env) { nil }
      let(:auth_config) { {} }
      let(:config) { { 'mode' => 'smtp', 'host' => 'smtp.example.com' }.merge(auth_config) }

      before do
        allow(ENV).to receive(:fetch).and_call_original
        allow(ENV).to receive(:fetch).with('SMTP_AUTH', nil).and_return(smtp_auth_env)
      end

      def forwarded_auth
        described_class.provider_credentials('smtp')['auth']
      end

      context 'when the config names a mechanism' do
        let(:auth_config) { { 'auth' => 'login' } }
        let(:smtp_auth_env) { 'cram_md5' }

        it 'forwards the config value over SMTP_AUTH' do
          expect(forwarded_auth).to eq('login')
        end
      end

      context 'when the config value is blank' do
        let(:auth_config) { { 'auth' => '' } }
        let(:smtp_auth_env) { 'login' }

        # Same rule as host, user, pass and domain: first non-blank wins.
        it 'falls through to SMTP_AUTH' do
          expect(forwarded_auth).to eq('login')
        end
      end

      context 'when the config value is false' do
        let(:auth_config) { { 'auth' => false } }

        it 'forwards false so the backend rejects it instead of selecting PLAIN' do
          expect(forwarded_auth).to be(false)
        end

        it 'makes the SMTP backend refuse it when credentials are configured' do
          creds = described_class.provider_credentials('smtp').merge('username' => 'u', 'password' => 'p')

          expect { Onetime::Mail::Delivery::SMTP.new(creds) }
            .to raise_error(ArgumentError, /Unsupported SMTP auth method "false"/)
        end
      end

      context 'when neither config nor SMTP_AUTH is set' do
        it 'forwards nil, which the backend treats as PLAIN' do
          expect(forwarded_auth).to be_nil
        end
      end
    end

    # fastaccept controls whether SMTP2GO returns per-recipient accounting,
    # so it has to survive the trip from config/ENV into the hash that
    # constructs Delivery::Smtp2go — including the .compact at the end of
    # smtp2go_provider_config, which would drop a nil.
    context 'with SMTP2GO fastaccept' do
      subject(:credentials) { described_class.provider_credentials('smtp2go') }

      let(:config) { { 'smtp2go_api_key' => 'api-key-123' } }
      let(:provider_section) { {} }

      around do |example|
        saved = ENV.fetch('CUSTOM_MAIL_SMTP2GO_FASTACCEPT', nil)
        ENV.delete('CUSTOM_MAIL_SMTP2GO_FASTACCEPT')
        example.run
      ensure
        saved.nil? ? ENV.delete('CUSTOM_MAIL_SMTP2GO_FASTACCEPT') : (ENV['CUSTOM_MAIL_SMTP2GO_FASTACCEPT'] = saved)
      end

      before do
        stub_emailer_config(config, email_providers: { 'smtp2go' => provider_section })
      end

      it 'defaults to false when neither config nor ENV is set' do
        expect(credentials).to include('fastaccept' => false)
      end

      context 'when the provider config section sets it' do
        let(:provider_section) { { 'fastaccept' => true } }

        it 'wins over the ENV fallback' do
          ENV['CUSTOM_MAIL_SMTP2GO_FASTACCEPT'] = 'false'

          expect(credentials).to include('fastaccept' => true)
        end
      end

      context 'when the provider config section sets it to false' do
        let(:provider_section) { { 'fastaccept' => false } }

        it 'keeps the explicit false through .compact' do
          expect(credentials).to have_key('fastaccept')
          expect(credentials['fastaccept']).to be(false)
        end
      end

      context 'when the provider config section carries a string' do
        let(:provider_section) { { 'fastaccept' => 'true' } }

        it 'coerces to a real boolean' do
          expect(credentials['fastaccept']).to be(true)
        end
      end

      context 'when only ENV is set' do
        it 'falls back to the ENV value' do
          ENV['CUSTOM_MAIL_SMTP2GO_FASTACCEPT'] = 'true'

          expect(credentials['fastaccept']).to be(true)
        end

        it 'coerces a falsey token to a real boolean' do
          ENV['CUSTOM_MAIL_SMTP2GO_FASTACCEPT'] = 'false'

          expect(credentials['fastaccept']).to be(false)
        end

        it 'raises on an unrecognized token rather than silently defaulting' do
          ENV['CUSTOM_MAIL_SMTP2GO_FASTACCEPT'] = 'ture'

          expect { credentials }.to raise_error(Onetime::ConfigError, /CUSTOM_MAIL_SMTP2GO_FASTACCEPT/)
        end
      end
    end
  end
end

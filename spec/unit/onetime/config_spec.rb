# spec/unit/onetime/config_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Onetime::Config do
  describe '#apply_defaults' do
      let(:basic_config) do
        {
          'defaults' => { 'timeout' => 5, 'enabled' => true },
          'api' => { 'timeout' => 10 },
          'web' => {},
        }
      end

      let(:sentry_config) do
        {
          'defaults' => {
            'dsn' => 'default-dsn',
            'environment' => 'test',
            'enabled' => true,
          },
          'backend' => {
            'dsn' => 'backend-dsn',
            'traces_sample_rate' => 0.1,
          },
          'frontend' => {
            'path' => '/web',
            'profiles_sample_rate' => 0.2,
          },
        }
      end

      context 'with valid inputs' do
        it 'merges defaults into sections' do
          result = described_class.apply_defaults_to_peers(basic_config)
          expect(result['api']).to eq({ 'timeout' => 10, 'enabled' => true })
          expect(result['web']).to eq({ 'timeout' => 5, 'enabled' => true })
        end

        it 'handles sentry-specific configuration' do
          result = described_class.apply_defaults_to_peers(sentry_config)

          expect(result['backend']).to eq({
            'dsn' => 'backend-dsn',
            'environment' => 'test',
            'enabled' => true,
            'traces_sample_rate' => 0.1,
          })

          expect(result['frontend']).to eq({
            'dsn' => 'default-dsn',
            'environment' => 'test',
            'enabled' => true,
            'path' => '/web',
            'profiles_sample_rate' => 0.2,
          })
        end
      end

      context 'with edge cases' do
        it 'handles nil config' do
          expect(described_class.apply_defaults_to_peers(nil)).to eq({})
        end

        it 'handles empty config' do
          expect(described_class.apply_defaults_to_peers({})).to eq({})
        end

        it 'handles missing defaults section' do
          config = { 'api' => { 'timeout' => 10 } }
          result = described_class.apply_defaults_to_peers(config)
          expect(result).to eq({ 'api' => { 'timeout' => 10 } })
        end

        it 'skips non-hash section values' do
          config = {
            'defaults' => { 'timeout' => 5 },
            'api' => "invalid",
            'web' => { 'port' => 3000 },
          }
          result = described_class.apply_defaults_to_peers(config)
          expect(result.keys).to contain_exactly('web')
        end

        it 'preserves original defaults' do
          original = sentry_config['defaults'].dup
          described_class.apply_defaults_to_peers(sentry_config)
          expect(sentry_config['defaults']).to eq(original)
        end
      end

      # Contract relied on by Onetime::Initializers::SetupDiagnostics, which
      # reads diagnostics.sentry.backend.org_id (and equivalently workers/
      # frontend) at runtime. If this propagation ever regresses, strict
      # trace continuation silently turns off — this is the bug fixed in
      # commit af8bd0243 / PR #3007.
      context 'sentry org_id propagation contract' do
        let(:sentry_with_org_id) do
          {
            'defaults' => {
              'org_id' => 'org-abc-123',
              'environment' => 'test',
            },
            'backend'  => { 'dsn' => 'backend-dsn' },
            'frontend' => { 'dsn' => 'frontend-dsn' },
            'workers'  => { 'dsn' => 'workers-dsn' },
          }
        end

        it 'propagates org_id from defaults to every peer hash' do
          result = described_class.apply_defaults_to_peers(sentry_with_org_id)

          expect(result['backend']['org_id']).to  eq('org-abc-123')
          expect(result['frontend']['org_id']).to eq('org-abc-123')
          expect(result['workers']['org_id']).to  eq('org-abc-123')
        end

        it 'lets a peer override org_id from defaults' do
          sentry_with_org_id['workers']['org_id'] = 'org-workers-override'
          result = described_class.apply_defaults_to_peers(sentry_with_org_id)

          expect(result['backend']['org_id']).to eq('org-abc-123')
          expect(result['workers']['org_id']).to eq('org-workers-override')
        end

        it 'leaves org_id absent on peers when defaults omit it' do
          sentry_with_org_id['defaults'].delete('org_id')
          result = described_class.apply_defaults_to_peers(sentry_with_org_id)

          expect(result['backend']).not_to have_key('org_id')
          expect(result['frontend']).not_to have_key('org_id')
          expect(result['workers']).not_to have_key('org_id')
        end
      end
  end

  describe '#apply_defaults' do
    let(:config_with_defaults) do
      {
        'defaults' => { 'timeout' => 5, 'enabled' => true },
        'api' => { 'timeout' => 10 },
        'web' => {},
      }
    end

    let(:empty_config) { {} }
    let(:nil_config) { nil }

    let(:service_config) do
      {
        'defaults' => { 'dsn' => 'default-dsn', 'environment' => 'test' },
        'backend' => { 'dsn' => 'backend-dsn' },
        'frontend' => { 'path' => '/web' },
      }
    end

    it 'merges defaults into sections while preserving overrides' do
      result = described_class.apply_defaults_to_peers(config_with_defaults)

      expect(result['api']).to eq({ 'timeout' => 10, 'enabled' => true })
      expect(result['web']).to eq({ 'timeout' => 5, 'enabled' => true })
    end

    it 'handles empty config' do
      result = described_class.apply_defaults_to_peers(empty_config)
      expect(result).to eq({})
    end

    it 'handles nil config' do
      result = described_class.apply_defaults_to_peers(nil_config)
      expect(result).to eq({})
    end

    it 'preserves defaults when section value is nil' do
      config = {
        'defaults' => { 'dsn' => 'default-dsn' },
        'backend' => { 'dsn' => nil },
        'frontend' => { 'dsn' => nil },
      }
      result = described_class.apply_defaults_to_peers(config)
      expect(result['backend']['dsn']).to eq('default-dsn')
      expect(result['frontend']['dsn']).to eq('default-dsn')
    end

    it 'processes real world service config correctly' do
      result = described_class.apply_defaults_to_peers(service_config)

      expect(result['backend']).to eq({
        'dsn' => 'backend-dsn',
        'environment' => 'test',
      })

      expect(result['frontend']).to eq({
        'dsn' => 'default-dsn',
        'environment' => 'test',
        'path' => '/web',
      })
    end

    it 'preserves original defaults hash' do
      original_defaults = service_config['defaults'].dup
      described_class.apply_defaults_to_peers(service_config)

      expect(service_config['defaults']).to eq(original_defaults)
    end
  end

  describe '#load (layered defaults)' do
    it 'merges defaults file as base layer under environment config' do
      defaults_path = Onetime::Utils::ConfigResolver.defaults_path('config')
      skip 'No config.defaults.yaml found' unless defaults_path

      config = described_class.load

      # email_providers is defined in config.defaults.yaml but not in
      # config.test.yaml — layered loading makes it visible (#3322)
      expect(config).to have_key('email_providers')
    end

    it 'lets environment config override defaults' do
      config = described_class.load

      # config.test.yaml sets emailer.mode to 'logger', which should
      # override whatever config.defaults.yaml sets
      expect(config.dig('emailer', 'mode')).to eq('logger')
    end

    it 'preserves defaults for sections not in environment config' do
      defaults_path = Onetime::Utils::ConfigResolver.defaults_path('config')
      skip 'No config.defaults.yaml found' unless defaults_path

      config = described_class.load

      # compatibility section exists in defaults but not in test config;
      # after layered merge it should be present
      expect(config).to have_key('compatibility')
    end
  end

  describe '#before_load' do
    before do
      # Store original environment variables
      @original_env = ENV.to_hash
    end

    after do
      # Restore original environment variables
      ENV.clear
      @original_env.each { |k, v| ENV[k] = v }
    end

    context 'backwards compatability in v0.20.6' do
      context 'when REGIONS_ENABLED is set' do
        it 'keeps the REGIONS_ENABLED value' do
          ENV['REGIONS_ENABLED'] = 'TESTA'
          ENV.delete('REGIONS_ENABLE')

          described_class.before_load

          expect(ENV['REGIONS_ENABLED']).to eq('TESTA')
        end
      end

      context 'when REGIONS_ENABLE is set but REGIONS_ENABLED is not' do
        it 'copies REGIONS_ENABLE value to REGIONS_ENABLED' do
          ENV.delete('REGIONS_ENABLED')
          ENV['REGIONS_ENABLE'] = 'TESTB'

          described_class.before_load

          expect(ENV['REGIONS_ENABLED']).to eq('TESTB')
        end
      end

      context 'when both REGIONS_ENABLED and REGIONS_ENABLE are set' do
        it 'prioritizes REGIONS_ENABLED' do
          ENV['REGIONS_ENABLED'] = 'TESTA'
          ENV['REGIONS_ENABLE'] = 'TESTB'

          described_class.before_load

          expect(ENV['REGIONS_ENABLED']).to eq('TESTA')
        end
      end

      context 'when neither REGIONS_ENABLED nor REGIONS_ENABLE are set' do
        it 'sets REGIONS_ENABLED to false' do
          ENV.delete('REGIONS_ENABLED')
          ENV.delete('REGIONS_ENABLE')

          described_class.before_load

          expect(ENV['REGIONS_ENABLED']).to eq('false')
        end
      end
    end
  end

  describe '#after_load' do
    # after_load sets Onetime.d9s_enabled from the config it is given.
    around do |example|
      d9s_enabled = Onetime.d9s_enabled
      example.run
    ensure
      Onetime.d9s_enabled = d9s_enabled
    end

    context 'key types' do
      def string_keys_only?(obj)
        case obj
        when Hash then obj.all? { |key, value| key.is_a?(String) && string_keys_only?(value) }
        when Array then obj.all? { |item| string_keys_only?(item) }
        else true
        end
      end

      it 'returns String keys at every level for Symbol-keyed input' do
        result = described_class.after_load(
          site: { secret: 'test-secret', host: 'example.com', session: { key: 'x' } },
          mail: { truemail: { default_validation_type: :regex } },
          features: { regions: { jurisdictions: [{ identifier: 'EU', domain: 'eu.example.com' }] } },
          compatibility: { deprecated_config_mode: 'silent' },
        )

        expect(string_keys_only?(result)).to be(true)
        expect(result.dig('site', 'host')).to eq('example.com')
        expect(result.dig('mail', 'truemail', 'default_validation_type')).to eq(:regex)
        expect(result.dig('features', 'regions', 'jurisdictions', 0, 'identifier')).to eq('EU')
      end

      # diagnostics is rebuilt from the config as given, before DEFAULTS are
      # merged in, so it must be read from the String-keyed copy too.
      context 'under diagnostics' do
        let(:base) do
          {
            'site' => { 'secret' => 'test-secret', 'host' => 'example.com' },
            'mail' => { 'truemail' => {} },
            'compatibility' => { 'deprecated_config_mode' => 'silent' },
          }
        end

        it 'returns String keys and keeps the values for Symbol-keyed input' do
          result = described_class.after_load(
            base.merge('diagnostics' => { 'sentry' => { 'backend' => { dsn: 'https://k@sentry.example/1' } } }),
          )

          expect(string_keys_only?(result)).to be(true)
          expect(result.get('diagnostics.sentry.backend.dsn')).to eq('https://k@sentry.example/1')
        end

        it 'reads a diagnostics section given under a Symbol key' do
          result = described_class.after_load(
            base.merge(diagnostics: { 'sentry' => { 'frontend' => { 'dsn' => 'https://k@sentry.example/2' } } }),
          )

          expect(result.get('diagnostics.sentry.frontend.dsn')).to eq('https://k@sentry.example/2')
        end

        it 'treats an empty diagnostics section as unset' do
          result = described_class.after_load(base.merge('diagnostics' => nil))

          expect(result.get('diagnostics.enabled')).to be(false)
          expect(result.get('diagnostics.sentry.backend')).to eq({})
        end
      end

      it 'returns String keys at every level for the suite config' do
        expect(string_keys_only?(OT.conf)).to be(true)
      end

      it 'raises ConfigError when a key is set both as a Symbol and as a String' do
        config = {
          'site' => { 'secret' => 'test-secret', :host => 'one.example.com', 'host' => 'two.example.com' },
        }

        expect { described_class.after_load(config) }.to raise_error(OT::ConfigError, /'site.host' is set twice/)
      end

      it 'names the Array position in a collision inside a list' do
        config = {
          'site' => { 'secret' => 'test-secret' },
          'features' => { 'regions' => { 'jurisdictions' => [{ :identifier => 'EU', 'identifier' => 'CA' }] } },
        }

        expect { described_class.after_load(config) }.to raise_error(
          OT::ConfigError, /'features.regions.jurisdictions\[0\].identifier' is set twice/
        )
      end
    end

    context 'jurisdiction parsing from JURISDICTIONS env var' do
      # Use 'silent' to bypass deprecation check - we're testing parsing, not deprecation
      def build_config(jurisdictions_value)
        {
          'site' => { 'secret' => 'test-secret' },
          'mail' => { 'truemail' => {} },
          'features' => { 'regions' => { 'jurisdictions' => jurisdictions_value } },
          'compatibility' => { 'deprecated_config_mode' => 'silent' },
        }
      end

      it 'parses single jurisdiction from env format with i18n key' do
        config = build_config('EU:eu.example.com')

        result = described_class.after_load(config)
        jurisdictions = result.dig('features', 'regions', 'jurisdictions')

        expect(jurisdictions).to eq([
          {
            'identifier' => 'EU',
            'domain' => 'eu.example.com',
            'display_name_i18n_key' => 'web.regions.jurisdictions.eu.name',
          },
        ])
      end

      it 'parses multiple jurisdictions from env format with i18n keys' do
        config = build_config('EU:eu.example.com,CA:ca.example.com,US:us.example.com')

        result = described_class.after_load(config)
        jurisdictions = result.dig('features', 'regions', 'jurisdictions')

        expect(jurisdictions).to eq([
          {
            'identifier' => 'EU',
            'domain' => 'eu.example.com',
            'display_name_i18n_key' => 'web.regions.jurisdictions.eu.name',
          },
          {
            'identifier' => 'CA',
            'domain' => 'ca.example.com',
            'display_name_i18n_key' => 'web.regions.jurisdictions.ca.name',
          },
          {
            'identifier' => 'US',
            'domain' => 'us.example.com',
            'display_name_i18n_key' => 'web.regions.jurisdictions.us.name',
          },
        ])
      end

      it 'handles empty string as empty array' do
        config = build_config('')

        result = described_class.after_load(config)
        jurisdictions = result.dig('features', 'regions', 'jurisdictions')

        expect(jurisdictions).to eq([])
      end

      it 'handles nil as empty array' do
        config = build_config(nil)

        result = described_class.after_load(config)
        jurisdictions = result.dig('features', 'regions', 'jurisdictions')

        expect(jurisdictions).to eq([])
      end

      it 'trims whitespace around entries' do
        config = build_config(' EU:eu.example.com , CA:ca.example.com ')

        result = described_class.after_load(config)
        jurisdictions = result.dig('features', 'regions', 'jurisdictions')

        expect(jurisdictions[0]['identifier']).to eq('EU')
        expect(jurisdictions[0]['domain']).to eq('eu.example.com')
        expect(jurisdictions[1]['identifier']).to eq('CA')
        expect(jurisdictions[1]['domain']).to eq('ca.example.com')
      end

      it 'handles trailing comma gracefully' do
        config = build_config('EU:eu.example.com,CA:ca.example.com,')

        result = described_class.after_load(config)
        jurisdictions = result.dig('features', 'regions', 'jurisdictions')

        expect(jurisdictions.length).to eq(2)
        expect(jurisdictions[0]['identifier']).to eq('EU')
        expect(jurisdictions[1]['identifier']).to eq('CA')
      end

      it 'raises OT::Problem when domain is missing' do
        config = build_config('EU:')

        expect {
          described_class.after_load(config)
        }.to raise_error(OT::Problem, /Invalid JURISDICTIONS format:.*EU:.*expected ID:domain/)
      end

      it 'raises OT::Problem when identifier is missing' do
        config = build_config(':domain.com')

        expect {
          described_class.after_load(config)
        }.to raise_error(OT::Problem, /Invalid JURISDICTIONS format:.*:domain.com.*expected ID:domain/)
      end

      it 'raises OT::Problem for entry with only colon' do
        config = build_config(':')

        expect {
          described_class.after_load(config)
        }.to raise_error(OT::Problem, /Invalid JURISDICTIONS format/)
      end

      it 'handles entry with multiple colons (domain with port)' do
        config = build_config('EU:eu.example.com:8443')

        result = described_class.after_load(config)
        jurisdictions = result.dig('features', 'regions', 'jurisdictions')

        # split(':', 2) preserves the port in domain
        expect(jurisdictions).to eq([
          {
            'identifier' => 'EU',
            'domain' => 'eu.example.com:8443',
            'display_name_i18n_key' => 'web.regions.jurisdictions.eu.name',
          },
        ])
      end

      it 'preserves existing array format and adds i18n key' do
        config = build_config([{ 'identifier' => 'AT', 'domain' => 'at.example.com' }])

        result = described_class.after_load(config)
        jurisdictions = result.dig('features', 'regions', 'jurisdictions')

        expect(jurisdictions).to eq([
          {
            'identifier' => 'AT',
            'domain' => 'at.example.com',
            'display_name_i18n_key' => 'web.regions.jurisdictions.at.name',
          },
        ])
      end
    end

    context 'deprecation detection for YAML jurisdictions array' do
      def build_deprecated_config
        {
          'site' => { 'secret' => 'test-secret' },
          'mail' => { 'truemail' => {} },
          'features' => {
            'regions' => {
              'jurisdictions' => [
                { 'identifier' => 'EU', 'domain' => 'eu.example.com' },
              ],
            },
          },
        }
      end

      it 'raises ConfigError in strict mode (default) when YAML array is present' do
        config = build_deprecated_config
        # strict is the default when not specified

        expect {
          described_class.after_load(config)
        }.to raise_error(OT::ConfigError, /jurisdictions array format is deprecated/)
      end

      it 'logs warning in warn mode when YAML array is present' do
        config = build_deprecated_config.merge(
          'compatibility' => { 'deprecated_config_mode' => 'warn' }
        )

        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*jurisdictions array format/)

        expect {
          described_class.after_load(config)
        }.not_to raise_error
      end

      it 'ignores deprecation in silent mode' do
        config = build_deprecated_config.merge(
          'compatibility' => { 'deprecated_config_mode' => 'silent' }
        )

        expect {
          described_class.after_load(config)
        }.not_to raise_error
      end
    end

    context 'soft deprecations (severity: :warn) for legacy brand config (#3612)' do
      def stub_env(env)
        # Strip the legacy brand env vars from the base env so ambient values
        # (e.g. from .env) don't bleed into cases.
        base = ENV.to_h.reject { |k, _| %w[SITE_NAME LOGO_URL LOGO_ALT].include?(k) }
        stub_const('ENV', base.merge(env))
      end

      def build_config(mode = nil)
        conf = {
          'site' => { 'secret' => 'test-secret' },
          'mail' => { 'truemail' => {} },
        }
        conf['compatibility'] = { 'deprecated_config_mode' => mode } if mode
        conf
      end

      it 'logs SITE_NAME under strict mode (default) and boot continues' do
        stub_env('SITE_NAME' => 'Legacy Brand')

        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*SITE_NAME is deprecated/)

        result = nil
        expect {
          result = described_class.after_load(build_config)
        }.not_to raise_error
        # The legacy value still works: normalize_brand adopts it as fallback.
        expect(result.dig('brand', 'product_name')).to eq('Legacy Brand')
      end

      it 'logs the header.branding path under strict mode and strips the subtree' do
        stub_env({})
        config = build_config
        config['site']['interface'] = {
          'ui' => { 'header' => { 'branding' => { 'site_name' => 'Legacy' } } },
        }

        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*header\.branding is deprecated/)

        result = described_class.after_load(config)
        expect(result.dig('site', 'interface', 'ui', 'header')).not_to have_key('branding')
        expect(result.dig('brand', 'product_name')).to eq('Legacy')
      end

      it 'logs LOGO_URL and LOGO_ALT under strict mode and boot continues' do
        stub_env('LOGO_URL' => 'https://cdn.example.com/legacy.svg',
                 'LOGO_ALT' => 'Legacy mark')

        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*LOGO_URL is deprecated/)
        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*LOGO_ALT is deprecated/)

        result = nil
        expect {
          result = described_class.after_load(build_config)
        }.not_to raise_error
        expect(result.dig('brand', 'logo_url')).to eq('https://cdn.example.com/legacy.svg')
        expect(result.dig('brand', 'logo_alt')).to eq('Legacy mark')
      end

      it 'still raises for removed keys (site.domains) under strict mode' do
        stub_env({})
        config = build_config
        config['site']['domains'] = { 'enabled' => true }

        expect {
          described_class.after_load(config)
        }.to raise_error(OT::ConfigError, /site\.domains is ignored/)
      end

      it 'logs soft entries even when a hard entry raises under strict mode' do
        stub_env('SITE_NAME' => 'Legacy Brand')
        config = build_config
        config['site']['domains'] = { 'enabled' => true }

        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*SITE_NAME is deprecated/)

        expect {
          described_class.after_load(config)
        }.to raise_error(OT::ConfigError, /site\.domains is ignored/)
      end

      it 'logs both soft and hard entries under warn mode without raising' do
        stub_env('SITE_NAME' => 'Legacy Brand')
        config = build_config('warn')
        config['site']['domains'] = { 'enabled' => true }

        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*SITE_NAME is deprecated/)
        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*site\.domains is ignored/)

        expect {
          described_class.after_load(config)
        }.not_to raise_error
      end

      it 'suppresses soft warnings under silent mode' do
        stub_env('SITE_NAME' => 'Legacy Brand')

        expect(OT).not_to receive(:le).with(/CONFIG DEPRECATION/)

        result = nil
        expect {
          result = described_class.after_load(build_config('silent'))
        }.not_to raise_error
        # Silent only mutes the report; the fallback shim still applies.
        expect(result.dig('brand', 'product_name')).to eq('Legacy Brand')
      end
    end

    context 'soft deprecations (severity: :warn) for renamed WebAuthn env flags' do
      # WEBAUTHN_AUTOFILL / WEBAUTHN_VERIFY_ACCOUNT were renamed to the AUTH_
      # prefixed family (and switched from presence-based to == 'true'
      # semantics). No fallback shim — the features were never functional under
      # the old names — so the entries only point operators at the rename and
      # must never refuse boot.
      def stub_env(env)
        base = ENV.to_h.reject do |k, _|
          %w[WEBAUTHN_AUTOFILL WEBAUTHN_VERIFY_ACCOUNT].include?(k)
        end
        stub_const('ENV', base.merge(env))
      end

      def build_config(mode = nil)
        conf = {
          'site' => { 'secret' => 'test-secret' },
          'mail' => { 'truemail' => {} },
        }
        conf['compatibility'] = { 'deprecated_config_mode' => mode } if mode
        conf
      end

      it 'logs WEBAUTHN_AUTOFILL under strict mode (default) and boot continues' do
        # Presence-based history: ANY value (even 'false') used to enable the
        # feature, so any set value deserves the pointer at the new name.
        stub_env('WEBAUTHN_AUTOFILL' => 'false')

        expect(OT).to receive(:le)
          .with(/CONFIG DEPRECATION:.*WEBAUTHN_AUTOFILL is ignored.*AUTH_WEBAUTHN_AUTOFILL/m)

        expect {
          described_class.after_load(build_config)
        }.not_to raise_error
      end

      it 'logs WEBAUTHN_VERIFY_ACCOUNT under strict mode and boot continues' do
        stub_env('WEBAUTHN_VERIFY_ACCOUNT' => '1')

        expect(OT).to receive(:le)
          .with(/CONFIG DEPRECATION:.*WEBAUTHN_VERIFY_ACCOUNT is ignored.*AUTH_WEBAUTHN_VERIFY_ACCOUNT/m)

        expect {
          described_class.after_load(build_config)
        }.not_to raise_error
      end

      it 'stays quiet when only the NEW names are set' do
        stub_env('AUTH_WEBAUTHN_AUTOFILL' => 'true', 'AUTH_WEBAUTHN_VERIFY_ACCOUNT' => 'true')

        expect(OT).not_to receive(:le).with(/WEBAUTHN.*is ignored/)

        expect {
          described_class.after_load(build_config)
        }.not_to raise_error
      end
    end

    context 'soft deprecations (severity: :warn) for the removed feedback feature' do
      # The end-user feedback feature was removed along with its settings. A
      # leftover env var or config.yaml key must log a hint and never refuse
      # boot, even under the default strict policy.
      def stub_env(env)
        removed = %w[
          FEEDBACK_TO_EMAIL VALKEY_DBS_FEEDBACK REDIS_DBS_FEEDBACK
          WORKSPACE_FEEDBACK_URL WORKSPACE_FEEDBACK_ENABLED
        ]
        base    = ENV.to_h.reject { |k, _| removed.include?(k) }
        stub_const('ENV', base.merge(env))
      end

      def build_config
        {
          'site' => { 'secret' => 'test-secret' },
          'mail' => { 'truemail' => {} },
        }
      end

      {
        'FEEDBACK_TO_EMAIL' => 'staff@example.com',
        'VALKEY_DBS_FEEDBACK' => '3',
        'REDIS_DBS_FEEDBACK' => '3',
        'WORKSPACE_FEEDBACK_URL' => '/feedback',
        'WORKSPACE_FEEDBACK_ENABLED' => 'false',
      }.each do |name, value|
        it "logs #{name} under strict mode (default) and boot continues" do
          stub_env(name => value)

          expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*#{name}.*is ignored/m)

          expect {
            described_class.after_load(build_config)
          }.not_to raise_error
        end
      end

      it 'logs leftover emailer.feedback_to and redis.dbs.feedback keys without raising' do
        # check_deprecations directly: the config-path branch, with an old
        # config.yaml's keys and the default strict policy.
        stub_env({})
        conf = {
          'emailer' => { 'feedback_to' => 'staff@example.com' },
          'redis' => { 'dbs' => { 'feedback' => 0 } },
        }

        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*emailer\.feedback_to/m)
        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*redis\.dbs\.feedback/m)

        expect {
          described_class.check_deprecations(conf)
        }.not_to raise_error
      end
    end

    context 'leftover CONTACT_URL=/feedback (the removed feedback page)' do
      # Installs that copied the old .env.reference still carry
      # CONTACT_URL=/feedback. That route is gone, so the value is treated as
      # unset (footer Contact link hidden, email contact link falls back) and
      # a CONFIG DEPRECATION warning names the fix. It never refuses boot.
      def conf_with_contact(url)
        {
          'site' => {
            'secret' => 'test-secret',
            'interface' => {
              'ui' => {
                'footer_links' => {
                  'enabled' => true,
                  'groups' => [
                    {
                      'name' => 'support',
                      'links' => [
                        { 'text' => 'About', 'i18n_key' => 'web.COMMON.about', 'url' => '/feedback' },
                        { 'text' => 'Contact', 'i18n_key' => 'web.footer.contact', 'url' => url },
                      ],
                    },
                  ],
                },
              },
            },
          },
          'mail' => { 'truemail' => {} },
        }
      end

      def contact_link(conf)
        conf.dig('site', 'interface', 'ui', 'footer_links', 'groups', 0, 'links')
          .find { |link| link['i18n_key'] == 'web.footer.contact' }
      end

      ['/feedback', '/feedback/', '/feedback?src=footer', '/feedback/?a=1', ' /feedback '].each do |legacy|
        it "blanks #{legacy.inspect} and logs a CONFIG DEPRECATION warning" do
          conf = conf_with_contact(legacy)

          expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*CONTACT_URL.*feedback/m)

          described_class.normalize_contact_url(conf)

          expect(contact_link(conf)['url']).to eq('')
          expect(described_class.contact_url(conf)).to be_nil
        end
      end

      ['https://example.com/contact', '/contact', '/feedbackform', '/feedback-us', 'https://example.com/feedback'].each do |kept|
        it "keeps #{kept.inspect} and stays quiet" do
          conf = conf_with_contact(kept)

          expect(OT).not_to receive(:le).with(/CONTACT_URL/)

          described_class.normalize_contact_url(conf)

          expect(contact_link(conf)['url']).to eq(kept)
          expect(described_class.contact_url(conf)).to eq(kept)
        end
      end

      it 'only touches the Contact link, not other links that happen to say /feedback' do
        conf = conf_with_contact('/feedback')
        allow(OT).to receive(:le)

        described_class.normalize_contact_url(conf)

        about = conf.dig('site', 'interface', 'ui', 'footer_links', 'groups', 0, 'links', 0)
        expect(about['url']).to eq('/feedback')
      end

      it 'returns nil from contact_url when the link is empty, missing, or footer_links is absent' do
        expect(described_class.contact_url(conf_with_contact(''))).to be_nil
        expect(described_class.contact_url(conf_with_contact(nil))).to be_nil
        expect(described_class.contact_url({ 'site' => {} })).to be_nil
        expect(described_class.contact_url(nil)).to be_nil
      end

      it 'tolerates a missing or malformed footer_links subtree' do
        expect { described_class.normalize_contact_url({}) }.not_to raise_error
        expect {
          described_class.normalize_contact_url(
            { 'site' => { 'interface' => { 'ui' => { 'footer_links' => { 'groups' => 'oops' } } } } },
          )
        }.not_to raise_error
      end

      it 'is applied during after_load under the default strict policy without raising' do
        allow(OT).to receive(:le)
        expect(OT).to receive(:le).with(/CONFIG DEPRECATION:.*CONTACT_URL/m)

        result = nil
        expect {
          result = described_class.after_load(conf_with_contact('/feedback'))
        }.not_to raise_error

        expect(contact_link(result)['url']).to eq('')
      end
    end

    context 'site configuration validation' do
      it 'uses default values when site has minimal config' do
        raw_config = {
          'site' => {
            'secret' => 'anyvaluewilldo',
          },
          'mail' => {
            'truemail' => {},
          },
        }

        expect {
          described_class.after_load(raw_config)
        }.not_to raise_error
      end

      it 'raises heck when site.secret is nil' do
        config = {
          'site' => { 'secret' => nil },
          'development' => {},
          'mail' => {
            'truemail' => {},
          },
        }

        expect {
          described_class.after_load(config)
        }.to raise_error(OT::Problem, /Global secret cannot be nil/)
      end

      it 'raises heck when site.secret is CHANGEME (same behaviour as nil)' do
        config = {
          'site' => { 'secret' => 'CHANGEME' },
          'development' => {},
          'mail' => {
            'truemail' => {},
          },
        }

        expect {
          described_class.after_load(config)
        }.to raise_error(OT::Problem, /Global secret cannot be nil/)
      end

      it 'handles missing site.authentication section' do
        config = {
          'site' => { 'secret' => '1234' },
          'mail' => {
            'truemail' => {},
          },
        }

        expect {
          described_class.after_load(config)
        }.not_to raise_error
      end
    end

    # ADR-025: a deployment artifact (production container image, no Vite
    # toolchain) booted in development frontend mode would proxy /dist/* to a
    # Vite server it cannot reach, silently 500-ing every asset. Refuse to boot.
    context 'development frontend mode without a Vite toolchain (ADR-025)' do
      let(:dev_config) do
        {
          'site' => { 'secret' => 'anyvaluewilldo' },
          'development' => { 'enabled' => true },
          'mail' => { 'truemail' => {} },
        }
      end

      it 'refuses to boot when the frontend toolchain is unavailable' do
        allow(described_class).to receive(:frontend_dev_workflow_available?).and_return(false)

        expect {
          described_class.after_load(dev_config)
        }.to raise_error(OT::Problem, /no Vite frontend toolchain/)
      end

      it 'boots when the frontend toolchain is available (host dev)' do
        allow(described_class).to receive(:frontend_dev_workflow_available?).and_return(true)

        expect {
          described_class.after_load(dev_config)
        }.not_to raise_error
      end

      it 'does not fire when development frontend mode is off (deployment default)' do
        allow(described_class).to receive(:frontend_dev_workflow_available?).and_return(false)
        config = dev_config.merge('development' => { 'enabled' => false })

        expect {
          described_class.after_load(config)
        }.not_to raise_error
      end
    end

    describe '.frontend_dev_workflow_available?' do
      it 'is true when the Vite toolchain binary exists' do
        stub_const('ENV', { 'ONETIME_HOME' => '/app' })
        allow(File).to receive(:exist?).with('/app/node_modules/.bin/vite').and_return(true)

        expect(described_class.frontend_dev_workflow_available?).to be(true)
      end

      it 'is false when the toolchain is absent and no override is set' do
        stub_const('ENV', { 'ONETIME_HOME' => '/app' })
        allow(File).to receive(:exist?).with('/app/node_modules/.bin/vite').and_return(false)

        expect(described_class.frontend_dev_workflow_available?).to be(false)
      end

      it 'is true when ONETIME_ALLOW_DEV_FRONTEND opts into an external Vite' do
        stub_const('ENV', { 'ONETIME_HOME' => '/app', 'ONETIME_ALLOW_DEV_FRONTEND' => 'true' })

        expect(described_class.frontend_dev_workflow_available?).to be(true)
      end
    end
  end
end

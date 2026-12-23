# spec/unit/onetime/config/domain_anchors_spec.rb
#
# frozen_string_literal: true

# ADR-054 point 5: with the domains feature on, an anchor host that
# DomainStrategy cannot match stops the boot.
#
# Driven directly with explicit values, as link_domains_spec.rb drives
# validate_link_domains!, plus checks that raise_concerns calls it.
#
# Run with:
#   tests/lanes/run unit --only spec/unit/onetime/config/domain_anchors_spec.rb

require 'spec_helper'

RSpec.describe Onetime::Config, 'domain anchor validation (ADR-054)' do
  def validate(enabled: true, default_host: nil, site_host: nil)
    described_class.validate_domain_anchors!(
      enabled: enabled, default_host: default_host, site_host: site_host,
    )
  end

  describe '.validate_domain_anchors!' do
    context 'with the domains feature off' do
      it 'accepts a mistyped default, since the anchors are never parsed' do
        expect { validate(enabled: false, default_host: 'go.acme.cmo') }.not_to raise_error
      end

      it 'accepts no host at all' do
        expect { validate(enabled: nil) }.not_to raise_error
      end

      it "treats the string 'false' as off" do
        expect { validate(enabled: 'false', site_host: 'ots.lan') }.not_to raise_error
      end
    end

    context 'with the domains feature on and usable anchors' do
      [
        { default_host: 'example.com', site_host: 'app.example.com' },
        { default_host: nil, site_host: 'localhost:3000' },
        { default_host: nil, site_host: '127.0.0.1:3000' },
        { default_host: nil, site_host: '[::1]:3000' },
        { default_host: 'canonical.example.org', site_host: '127.0.0.1:3000' },
        { default_host: 'ots.test', site_host: 'nas.home.arpa' },
        { default_host: 'ots.internal', site_host: 'acme.localhost' },
        { default_host: '', site_host: 'example.com' },
      ].each do |anchors|
        it "accepts #{anchors.inspect}" do
          expect { validate(**anchors) }.not_to raise_error
        end
      end

      it "treats the string 'true' as on" do
        expect { validate(enabled: 'true', site_host: 'localhost:3000') }.not_to raise_error
      end
    end

    context 'with the domains feature on and a mistyped primary' do
      it 'raises for an unknown TLD in features.domains.default' do
        expect { validate(default_host: 'go.acme.cmo', site_host: 'localhost:3000') }
          .to raise_error(Onetime::ConfigError, /DEFAULT_DOMAIN \(features\.domains\.default\) "go\.acme\.cmo"/)
      end

      it 'raises for an unknown TLD in site.host when it is the primary' do
        expect { validate(site_host: 'ots.lan:3000') }
          .to raise_error(Onetime::ConfigError, /HOST \(site\.host\) "ots\.lan:3000"/)
      end

      it 'raises for a malformed name' do
        expect { validate(default_host: 'not a host') }
          .to raise_error(Onetime::ConfigError, /DEFAULT_DOMAIN/)
      end

      it 'tells the operator how to resolve it' do
        expect { validate(default_host: 'go.acme.cmo') }
          .to raise_error(Onetime::ConfigError, /DOMAINS_ENABLED=false/)
      end
    end

    context 'with the domains feature on and a mistyped secondary anchor' do
      it 'raises for site.host even when features.domains.default is good' do
        expect { validate(default_host: 'example.com', site_host: 'ots.lan') }
          .to raise_error(Onetime::ConfigError, /HOST \(site\.host\) "ots\.lan"/)
      end

      # Values an upgrade is likely to carry in HOST beside a public
      # DEFAULT_DOMAIN: a bare service name, a .lan name and
      # localhost.localdomain. Releases before 0.27.0 skipped such a host
      # with an error in the log and served the primary; the changelog
      # names these three as values to change before upgrading.
      %w[app:3000 ots.lan:3000 localhost.localdomain:3000].each do |host|
        it "raises for site.host #{host} beside a good features.domains.default" do
          expect { validate(default_host: 'secrets.example.com', site_host: host) }
            .to raise_error(Onetime::ConfigError, /HOST \(site\.host\) #{Regexp.escape(host.inspect)} is not a usable host/)
        end
      end

      it 'names both settings when both are bad' do
        expect { validate(default_host: 'go.acme.cmo', site_host: 'ots.lan') }
          .to raise_error(Onetime::ConfigError, /DEFAULT_DOMAIN.*and HOST/)
      end
    end

    context 'with the domains feature on and no anchor' do
      it 'raises when neither setting names a host' do
        expect { validate(default_host: nil, site_host: '  ') }
          .to raise_error(Onetime::ConfigError, /no primary domain/)
      end
    end

    # Kept in step with the middleware: the check accepts a host exactly
    # when DomainStrategy::Parser.parse_configured does.
    def matchable?(host)
      Onetime::Middleware::DomainStrategy::Parser.parse_configured(host)
      true
    rescue PublicSuffix::DomainInvalid
      false
    end

    def boots?(host)
      validate(site_host: host)
      true
    rescue Onetime::ConfigError
      false
    end

    %w[example.com localhost 127.0.0.1 ots.test go.acme.cmo ots.lan].each do |host|
      it "agrees with Parser.parse_configured on #{host}" do
        expect(boots?(host)).to eq(matchable?(host))
      end
    end
  end

  # validate_domain_anchors! alone stays green if the call site in
  # raise_concerns is deleted, so pin the wiring separately.
  describe '.raise_concerns wiring' do
    def conf_with(enabled:, default_host: nil, site_host: 'localhost:3000')
      {
        'site' => { 'secret' => 'a-test-secret', 'host' => site_host },
        'mail' => { 'truemail' => {} },
        'features' => { 'domains' => { 'enabled' => enabled, 'default' => default_host } },
      }
    end

    it 'aborts boot on a mistyped features.domains.default' do
      expect { described_class.raise_concerns(conf_with(enabled: true, default_host: 'go.acme.cmo')) }
        .to raise_error(Onetime::ConfigError, /DEFAULT_DOMAIN/)
    end

    it 'aborts boot on a mistyped site.host' do
      expect { described_class.raise_concerns(conf_with(enabled: true, site_host: 'ots.lan')) }
        .to raise_error(Onetime::ConfigError, /HOST \(site\.host\)/)
    end

    it 'boots on localhost with the domains feature on' do
      expect { described_class.raise_concerns(conf_with(enabled: true)) }.not_to raise_error
    end

    it 'boots on a mistyped default with the domains feature off' do
      expect { described_class.raise_concerns(conf_with(enabled: false, default_host: 'go.acme.cmo')) }
        .not_to raise_error
    end
  end
end

# spec/unit/domains/logic/domains/get_dns_widget_token_spec.rb
#
# frozen_string_literal: true
#
# GetDnsWidgetToken answers for the strategy in effect for the domain the
# request names (ADR-015), when the caller can access that domain. The
# Approximated DNS widget is therefore offered for a domain held on
# approximated after the install has moved, and refused for one that has
# moved off it. A name the caller cannot access changes nothing.
#
# Allocated logic instance and unsaved records: no session, datastore or
# provider I/O.

require 'spec_helper'
require 'domains/logic/base'
require 'domains/logic/domains/get_dns_widget_token'

RSpec.describe DomainsAPI::Logic::Domains::GetDnsWidgetToken do
  let(:features) { Onetime::DomainValidation::Features }
  let(:cust) { instance_double(Onetime::Customer) }
  let(:token) { { available: true, token: 'tok', api_url: 'https://apx.example', expires_in: 600 } }

  before do
    allow_any_instance_of(Onetime::DomainValidation::ApproximatedStrategy)
      .to receive(:get_dns_widget_token).and_return(token)
  end

  after { features.reset! }

  def record(strategy: nil, accessible: true)
    domain                     = Onetime::CustomDomain.new(display_domain: 'secrets.example.com', org_id: 'org-widget-spec')
    domain.validation_strategy = strategy
    allow(domain).to receive(:accessible_by?).with(cust).and_return(accessible)
    domain
  end

  # The membership scope gate (Logic::Base#membership_scope_reaches?) is
  # exercised with real memberships in domain_scope_enforcement_spec.rb.
  def logic(params, found: nil, reaches: true)
    allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_return(found)
    instance = described_class.allocate
    instance.instance_variable_set(:@params, params)
    instance.instance_variable_set(:@cust, cust)
    allow(instance).to receive(:require_organization!)
    allow(instance).to receive(:membership_scope_reaches?).and_return(reaches)
    instance.process_params
    instance
  end

  # The install strategy for this example only, on a copy of OT.conf.
  def configure_install(install)
    conf = YAML.load(YAML.dump(OT.conf))
    ((conf['features'] ||= {})['domains'] ||= {})['validation_strategy'] = install
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
    features.configure(strategy_name: install, api_key: 'key')
  end

  def token_for(params, install:, found: nil)
    configure_install(install)
    instance = logic(params, found: found)
    instance.raise_concerns
    instance.process
  end

  def expect_unavailable(params, install:, found: nil)
    expect { token_for(params, install: install, found: found) }
      .to raise_error(OT::FormError, /DNS widget not available/)
  end

  context 'without a domain in the request' do
    it 'returns a token on an approximated install' do
      expect(token_for({}, install: 'approximated')).to eq(token: 'tok', api_url: 'https://apx.example', expires_in: 600)
      expect(Onetime::CustomDomain).not_to have_received(:load_by_display_domain)
    end

    it 'is unavailable on a caddy_on_demand install' do
      expect_unavailable({}, install: 'caddy_on_demand')
    end

    it 'is unavailable on a passthrough install' do
      expect_unavailable({}, install: 'passthrough')
    end
  end

  context 'with a domain the caller can access' do
    let(:params) { { 'domain' => ' secrets.example.com ' } }

    it 'looks the domain up by its trimmed display name' do
      token_for(params, install: 'approximated', found: record)

      expect(Onetime::CustomDomain).to have_received(:load_by_display_domain).with('secrets.example.com')
    end

    it 'returns a token for a domain held on approximated after the install moved' do
      expect(token_for(params, install: 'caddy_on_demand', found: record(strategy: 'approximated')))
        .to include(token: 'tok')
    end

    it 'is unavailable for a domain moved to caddy_on_demand on an approximated install' do
      expect_unavailable(params, install: 'approximated', found: record(strategy: 'caddy_on_demand'))
    end

    it 'follows the install for a domain with no strategy of its own' do
      expect(token_for(params, install: 'approximated', found: record)).to include(token: 'tok')
      expect_unavailable(params, install: 'caddy_on_demand', found: record)
    end
  end

  context 'with a domain the caller cannot access' do
    let(:params) { { 'domain' => 'secrets.example.com' } }

    it 'answers for the install, not for the domain' do
      other = record(strategy: 'approximated', accessible: false)

      expect_unavailable(params, install: 'caddy_on_demand', found: other)
    end

    it 'answers for the install when the membership scope does not reach it' do
      configure_install('caddy_on_demand')
      instance = logic(params, found: record(strategy: 'approximated'), reaches: false)

      expect { instance.raise_concerns }.to raise_error(OT::FormError, /DNS widget not available/)
    end

    it 'answers for the install when the name is unknown' do
      expect(token_for(params, install: 'approximated', found: nil)).to include(token: 'tok')
      expect_unavailable(params, install: 'caddy_on_demand', found: nil)
    end

    it 'answers for the install when the lookup raises' do
      configure_install('approximated')
      instance = logic(params)
      allow(Onetime::CustomDomain).to receive(:load_by_display_domain).and_raise(RuntimeError, 'datastore down')

      expect { instance.raise_concerns }.not_to raise_error
      expect(instance.process).to include(token: 'tok')
    end
  end

  it 'requires a signed-in customer' do
    configure_install('approximated')
    instance = logic({})
    instance.instance_variable_set(:@cust, nil)

    expect { instance.raise_concerns }.to raise_error(OT::FormError, /Authentication required/)
  end
end

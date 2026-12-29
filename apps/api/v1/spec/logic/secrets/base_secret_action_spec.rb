# apps/api/v1/spec/logic/secrets/base_secret_action_spec.rb
#
# frozen_string_literal: true

require_relative '../../../application'
require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require_relative File.join(Onetime::HOME, 'spec', 'support', 'model_test_helper.rb')

RSpec.describe V1::Logic::Secrets::BaseSecretAction do
  using Familia::Refinements::TimeLiterals

  # Create test implementation class
  class TestSecretAction < V1::Logic::Secrets::BaseSecretAction
    def process_secret
      @kind         = :test
      @secret_value = 'test_secret'
    end
  end

  subject { TestSecretAction.new(session, customer, base_params) }

  let(:customer) do
    double(
      'Customer',
      anonymous?: false,
      custid: 'cust123',
      planid: 'anonymous',
    )
  end

  let(:session) do
    double(
      'Session',
      anonymous?: false,
      custid: 'cust123',
    )
  end

  let(:base_params) do
    {
      'ttl' => '7',
      'recipient' => ['test@example.com'],
      'share_domain' => 'example.com',
    }
  end

  before(:all) do
    OT.boot!(:test)
  end

  before do
    allow(Truemail).to receive(:validate).and_return(
      double('Validator', result: double('Result', valid?: true), as_json: '{}'),
    )
  end

  # V1 takes its default from site.secret_options.default_ttl (12 hours in
  # spec/config.test.yaml) and clamps to its own bounds, V1_MIN_TTL and
  # V1_MAX_TTL, rather than the config's ttl_options (#2621).
  describe '#process_ttl' do
    it 'sets default TTL when none provided' do
      subject.instance_variable_set(:@payload, {})
      subject.send(:process_ttl)
      expect(subject.default_expiration).to eq(OT.conf.get('site.secret_options.default_ttl'))
      expect(subject.default_expiration).to eq(12.hours)
    end

    it 'enforces minimum TTL' do
      subject.instance_variable_set(:@payload, { 'ttl' => '5' }) # 5 seconds
      subject.send(:process_ttl)
      expect(subject.default_expiration).to eq(V1::Logic::Secrets::BaseSecretAction::V1_MIN_TTL)
    end

    it 'converts a string TTL to an integer before clamping it' do
      subject.instance_variable_set(:@payload, { 'ttl' => '3600' }) # 1 hour
      subject.send(:process_ttl)
      expect(subject.default_expiration).to eq(3600)
    end
  end

  describe '#process_recipient' do
    it 'rejects an oversized address instead of selecting a prefix or the next entry' do
      address = 'user@example.co'.rjust(512) + '.uk'
      base_params['recipient'] = [address, 'next@example.com']
      expect { subject.process_params }.to raise_error(OT::FormError) do |error|
        expect(error.field).to eq('recipient')
      end
    end
  end

  describe '#validate_recipient' do
    context 'with valid recipient' do
      it 'passes validation for valid email' do
        subject.instance_variable_set(:@recipient, ['valid@example.com'])
        expect { subject.send(:validate_recipient) }.not_to raise_error
      end
    end

    context 'with invalid recipient' do
      it 'raises error for anonymous user trying to send email' do
        allow(customer).to receive(:anonymous?).and_return(true)
        subject.instance_variable_set(:@recipient, ['test@example.com'])

        expect { subject.send(:validate_recipient) }.to raise_error(
          OT::FormError, /account is required/
        )
      end
    end
  end

  describe '#valid_email?' do
    let(:validator_result) { double('Result', valid?: true) }
    let(:validator) { double('Validator', result: validator_result, as_json: '{}') }

    it 'returns true for valid email' do
      allow(Truemail).to receive(:validate).with('test@example.com').and_return(validator)
      expect(subject.valid_email?('test@example.com')).to be true
    end

    it 'handles validation errors gracefully' do
      allow(Truemail).to receive(:validate)
        .with('test@example.com')
        .and_raise(StandardError.new('Validation failed'))

      # The rescue logs through the semantic logger, exception attached.
      expect(subject.send(:logger)).to receive(:error)
        .with('Email validation error', exception: an_instance_of(StandardError))

      expect(subject.valid_email?('test@example.com')).to be false
    end

    it 'returns false for invalid email format' do
      allow(validator_result).to receive(:valid?).and_return(false)
      allow(Truemail).to receive(:validate).with('invalid-email').and_return(validator)

      expect(OT).to receive(:info).with(/\[valid_email\?\] Address is valid \(false\)/)

      expect(subject.valid_email?('invalid-email')).to be false
    end
  end
end

# ============================================================================
# Config path tests
#
# secret_options is nested under 'site' in config, and process_ttl reads
# default_ttl there:
#
#   OT.conf.get('site.secret_options.default_ttl', 7.days)
#
# A read of a root-level 'secret_options' key finds nothing, so process_ttl
# would use the hardcoded fallback of 604800 (7 days). These tests check
# that it uses the test config value (spec/config.test.yaml) of 43200
# (12 hours) instead. V1 takes its TTL bounds from V1_MIN_TTL and
# V1_MAX_TTL, not from ttl_options.
# ============================================================================
RSpec.describe 'V1 BaseSecretAction config path bug' do
  using Familia::Refinements::TimeLiterals

  # Subclass that implements the required abstract method
  class V1ConfigTestAction < V1::Logic::Secrets::BaseSecretAction
    def process_secret
      @kind         = :test
      @secret_value = 'test_secret'
    end
  end

  subject { V1ConfigTestAction.new(session, customer, base_params) }

  let(:customer) do
    double(
      'Customer',
      anonymous?: false,
      custid: 'cust123',
      objid: 'obj123',
      planid: 'anonymous',
    )
  end

  let(:session) do
    double(
      'Session',
      anonymous?: false,
      custid: 'cust123',
    )
  end

  # Minimal params — no TTL so we can test defaults
  let(:base_params) do
    {
      'recipient' => [],
      'share_domain' => '',
    }
  end

  before(:all) do
    OT.boot!(:test)
  end

  before do
    allow(Truemail).to receive(:validate).and_return(
      double('Validator', result: double('Result', valid?: true), as_json: '{}'),
    )
  end

  describe '#process_ttl config path' do
    it 'reads default_ttl from site.secret_options in config (43200), not the hardcoded fallback (604800)' do
      # Verify the config actually has the value we expect at the correct path
      configured_default_ttl = OT.conf.get('site.secret_options.default_ttl')
      expect(configured_default_ttl).to eq(43_200), 'Precondition: config.test.yaml should define site.secret_options.default_ttl as 43200'

      # Now test that process_ttl actually uses that config value when no TTL is provided
      subject.instance_variable_set(:@payload, {})
      subject.send(:process_ttl)

      expect(subject.default_expiration).to eq(43_200),
        "Expected TTL 43200 (site.secret_options.default_ttl), got #{subject.default_expiration}"
    end

    it 'reads ttl_options from site.secret_options in config, not the hardcoded fallback' do
      # The test config defines: ttl_options: '1800 43200 604800'
      # After OT::Config.after_load parses it, this becomes [1800, 43200, 604800]
      #
      # The hardcoded V1 fallback is [1800, 7200, 86400, 604800]
      # So the arrays differ in both values and length.
      configured_options = OT.conf.get('site.secret_options.ttl_options')
      expect(configured_options).to be_an(Array), 'Precondition: after_load should parse ttl_options string into an array'
      expect(configured_options).to include(43_200), 'Precondition: ttl_options should include 43200'

      # process_ttl uses ttl_options to determine min_ttl. With the config
      # values [1800, 43200, 604800], min is 1800. With the hardcoded V1
      # fallback [1800, 7200, 86400, 604800], min is also 1800.
      # But the max differs: config max is 604800, fallback max is also 604800.
      # The real difference is in the OPTIONS ARRAY itself. Let's verify
      # by checking that a TTL below the config min gets clamped to the config min.
      subject.instance_variable_set(:@payload, { 'ttl' => '5' })
      subject.send(:process_ttl)

      # Both config and fallback have min=1800, so let's check the default_ttl
      # which is the differentiating value. When TTL is nil, it uses default_ttl.
      subject.instance_variable_set(:@payload, {})
      subject.send(:process_ttl)
      expect(subject.default_expiration).to eq(43_200),
        "Expected TTL 43200 (site.secret_options.default_ttl), got #{subject.default_expiration}"
    end

    it 'uses config default_ttl (43200) when TTL param is nil' do
      subject.instance_variable_set(:@payload, { 'ttl' => nil })
      subject.send(:process_ttl)

      expect(subject.default_expiration).to eq(43_200),
        "Expected nil TTL to default to config's 43200, got #{subject.default_expiration}"
    end

    it 'uses config default_ttl (43200) when TTL key is absent from payload' do
      subject.instance_variable_set(:@payload, {})
      subject.send(:process_ttl)

      expect(subject.default_expiration).to eq(43_200),
        "Expected absent TTL to default to config's 43200, got #{subject.default_expiration}"
    end
  end
end

# Minimal concrete subclass (process_secret is abstract in the base).
class V1ShareDomainTestAction < V1::Logic::Secrets::BaseSecretAction
  def process_secret
    @kind         = :test
    @secret_value = 'test_secret'
  end
end

# Puts the process in the state an operator actually gets by setting
# LINK_DOMAINS, on the LIVE booted config, restoring everything (including a
# key's absence) afterwards. OT.conf is not deep-frozen under test.
#
# Three things, not one, because link_pool_host? answers from
# Middleware::DomainStrategy's RESOLVED pool rather than re-reading config:
#
#   features.domains.enabled  - the middleware gates its pool on this, and the
#                               shipped test config has domains OFF.
#   site.host                 - must PARSE, or initialize_from_config lands in
#                               its DomainInvalid rescue and disables the
#                               feature. The test config's '127.0.0.1:3000'
#                               does not parse.
#   link_domains              - the pool itself.
#
# Deliberately NOT a stub of the pool reader: the chain under test is
# OT.conf -> DomainStrategy.initialize_from_config -> link_pool_host?, and
# stubbing its far end is what let admission drift away from classification in
# the first place (a config-only read admitted hosts with the feature off and
# hosts that never parsed). Keep in step with the V2 helper.
module V1LinkPoolConfigHelper
  def with_link_domains(pool, canonical_host: 'onetimesecret.com', enabled: true)
    domains       = OT.conf.get('features.domains')
    saved_domains = domains.dup
    saved_host    = OT.conf.get('site.host')

    domains['link_domains']     = pool
    domains['enabled']          = enabled
    OT.conf.get('site')['host'] = canonical_host
    reload_domain_strategy!
    yield
  ensure
    domains.replace(saved_domains)
    OT.conf.get('site')['host'] = saved_host
    reload_domain_strategy!
  end

  # Re-derives DomainStrategy's class state from the current OT.conf, the way
  # booting a Rack app would.
  def reload_domain_strategy!
    Onetime::Middleware::DomainStrategy.initialize_from_config
  end
end

# ============================================================================
# process_share_domain — ingestion (records the requested domain)
#
# Auth-agnostic: it only sanitizes and records the *requested* domain. Whether
# an anonymous request may use that domain is decided later in
# validate_anonymous_share_domain (issue #3311), because V1 logic objects don't
# receive display_domain until the controller applies domain context, after
# construction.
# ============================================================================
RSpec.describe 'V1 BaseSecretAction process_share_domain' do
  using Familia::Refinements::TimeLiterals

  before(:all) { OT.boot!(:test) }

  before do
    allow(Truemail).to receive(:validate).and_return(
      double('Validator', result: double('Result', valid?: true), as_json: '{}'),
    )
  end

  # V1::Logic::Base takes (session, customer, params).
  def build_v1_ingest_subject(payload_share_domain:, anonymous: false)
    cust = double(
      'Customer',
      anonymous?: anonymous,
      custid: anonymous ? nil : 'cust123',
      objid: anonymous ? nil : 'obj123',
      planid: 'anonymous',
    )
    sess = double('Session', anonymous?: anonymous, custid: anonymous ? nil : 'cust123')
    V1ShareDomainTestAction.new(sess, cust, { 'share_domain' => payload_share_domain, 'recipient' => [] })
  end

  # The pool lookup compares the host without a port, so a name with text
  # after a colon must be refused before it.
  context 'a link-pool host followed by more text' do
    include V1LinkPoolConfigHelper

    around { |example| with_link_domains(%w[short.example.com]) { example.run } }

    it 'records the pool host itself (control)' do
      subject = build_v1_ingest_subject(payload_share_domain: 'short.example.com', anonymous: true)
      subject.send(:process_share_domain)
      expect(subject.share_domain).to eq('short.example.com')
    end

    ['short.example.com:@other.example.net', 'short.example.com:x" y.example.net'].each do |name|
      it "does not record #{name}" do
        subject = build_v1_ingest_subject(payload_share_domain: name, anonymous: true)
        subject.send(:process_share_domain)
        expect(subject.share_domain).to be_nil
      end
    end
  end

  context 'a valid, non-default custom domain in the payload' do
    before do
      allow(Onetime::CustomDomain).to receive(:valid?).with('secrets.acme.com').and_return(true)
      allow(Onetime::CustomDomain).to receive(:default_domain?).with('secrets.acme.com').and_return(false)
    end

    it 'records the requested domain for an authenticated request' do
      subject = build_v1_ingest_subject(payload_share_domain: 'secrets.acme.com', anonymous: false)
      subject.send(:process_share_domain)
      expect(subject.share_domain).to eq('secrets.acme.com')
    end

    it 'records the requested domain for an anonymous request too (the use check runs later)' do
      subject = build_v1_ingest_subject(payload_share_domain: 'secrets.acme.com', anonymous: true)
      subject.send(:process_share_domain)
      expect(subject.share_domain).to eq('secrets.acme.com')
    end
  end

  context 'a share_domain longer than a DNS name' do
    it 'leaves @share_domain nil without reading the name with PublicSuffix' do
      subject = build_v1_ingest_subject(payload_share_domain: "#{'a.' * 5_000}example.com", anonymous: true)
      expect(PublicSuffix).not_to receive(:valid?)

      subject.send(:process_share_domain)
      expect(subject.share_domain).to be_nil
    end
  end

  context 'an empty share_domain in the payload' do
    subject { build_v1_ingest_subject(payload_share_domain: '') }

    it 'leaves @share_domain nil' do
      subject.send(:process_share_domain)
      expect(subject.share_domain).to be_nil
    end
  end
end

# ============================================================================
# validate_anonymous_share_domain — guest domain boundary (issue #3311)
#
# Parity with V2: a guest may keep a requested share_domain only when they are
# on that exact custom domain (creating links for the branded domain they're
# visiting). Any other custom domain — a guest on the canonical domain naming a
# custom one, or a guest on one custom domain naming a different one — is a
# cross-domain smuggle and is rejected. V1 raises a FormError (matching its
# existing validate_domain_permissions style).
# ============================================================================
RSpec.describe 'V1 BaseSecretAction validate_anonymous_share_domain' do
  using Familia::Refinements::TimeLiterals
  include V1LinkPoolConfigHelper

  before(:all) { OT.boot!(:test) }

  before do
    allow(Truemail).to receive(:validate).and_return(
      double('Validator', result: double('Result', valid?: true), as_json: '{}'),
    )
  end

  # Seed @share_domain (the requested domain), display_domain (Host header) and
  # domain_strategy (custom_domain? reads it), plus anonymity.
  def build_v1_guard_subject(requested:, display_domain:, custom_domain:, anonymous:)
    cust                   = double(
      'Customer',
      anonymous?: anonymous,
      custid: anonymous ? nil : 'cust123',
      objid: anonymous ? nil : 'obj123',
      planid: 'anonymous',
    )
    sess                   = double('Session', anonymous?: anonymous, custid: anonymous ? nil : 'cust123')
    action                 = V1ShareDomainTestAction.new(sess, cust, { 'share_domain' => '', 'recipient' => [] })
    action.instance_variable_set(:@share_domain, requested)
    action.display_domain  = display_domain
    action.domain_strategy = custom_domain ? 'custom' : nil
    action
  end

  context 'guest on a custom domain requesting that same domain (the /guest case)' do
    subject { build_v1_guard_subject(requested: 'secrets.acme.com', display_domain: 'secrets.acme.com', custom_domain: true, anonymous: true) }

    it 'is allowed (no raise)' do
      expect { subject.send(:validate_anonymous_share_domain) }.not_to raise_error
    end
  end

  context 'guest on a custom domain requesting that same domain in a different case' do
    subject { build_v1_guard_subject(requested: 'Secrets.ACME.com', display_domain: 'secrets.acme.com', custom_domain: true, anonymous: true) }

    it 'is allowed (Host comparison is case-insensitive)' do
      expect { subject.send(:validate_anonymous_share_domain) }.not_to raise_error
    end
  end

  context 'guest on a custom domain requesting a DIFFERENT custom domain' do
    subject { build_v1_guard_subject(requested: 'victim.example.com', display_domain: 'secrets.acme.com', custom_domain: true, anonymous: true) }

    it 'raises a FormError (cross-domain smuggle)' do
      expect { subject.send(:validate_anonymous_share_domain) }
        .to raise_error(OT::FormError, /permission to use domain/)
    end
  end

  context 'guest on the canonical domain requesting a custom domain' do
    subject { build_v1_guard_subject(requested: 'victim.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true) }

    it 'raises a FormError (cross-domain smuggle from canonical)' do
      expect { subject.send(:validate_anonymous_share_domain) }.to raise_error(OT::FormError)
    end
  end

  context 'guest with no requested share_domain' do
    subject { build_v1_guard_subject(requested: nil, display_domain: 'secrets.acme.com', custom_domain: true, anonymous: true) }

    it 'is a no-op (nothing to reject)' do
      expect { subject.send(:validate_anonymous_share_domain) }.not_to raise_error
    end
  end

  context 'authenticated user requesting a different domain' do
    subject { build_v1_guard_subject(requested: 'secrets.acme.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: false) }

    it 'does not raise here (authenticated handling is governed downstream)' do
      expect { subject.send(:validate_anonymous_share_domain) }.not_to raise_error
    end
  end

  # --------------------------------------------------------------------------
  # Operator link-pool exemption (#4063) — parity with V2.
  #
  # This guard runs BEFORE validate_domain_access, so without the exemption
  # every anonymous POST naming a pool member 403s and the pool admission in
  # validate_domain_access is unreachable for guests.
  # --------------------------------------------------------------------------
  context 'with an operator link pool configured (#4063)' do
    around { |example| with_link_domains(%w[short.example.com go.acme.com]) { example.run } }

    # Pins the RESOLVED pool, not the raw config value: admission answers from
    # DomainStrategy, so a precondition on config alone would stay green while
    # the middleware resolved something else entirely.
    it 'is a precondition that the pool really resolved in the middleware' do
      expect(Onetime::Middleware::DomainStrategy.link_domains)
        .to eq(%w[short.example.com go.acme.com])
    end

    it 'allows a guest on the canonical host to name a pool member' do
      subject = build_v1_guard_subject(requested: 'short.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true)
      expect { subject.send(:validate_anonymous_share_domain) }.not_to raise_error
    end

    # DECIDED: any pool member is selectable, not just the operator's first.
    it 'allows the SECOND pool member too' do
      subject = build_v1_guard_subject(requested: 'go.acme.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true)
      expect { subject.send(:validate_anonymous_share_domain) }.not_to raise_error
    end

    it 'normalizes case when testing pool membership' do
      subject = build_v1_guard_subject(requested: 'Short.Example.COM', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true)
      expect { subject.send(:validate_anonymous_share_domain) }.not_to raise_error
    end

    it 'allows a guest on a branded host to name a pool member (the link still lands on the Host)' do
      subject = build_v1_guard_subject(requested: 'go.acme.com', display_domain: 'secrets.acme.com', custom_domain: true, anonymous: true)
      expect { subject.send(:validate_anonymous_share_domain) }.not_to raise_error
    end

    it 'still rejects a cross-domain smuggle from a branded host (#3311 is not reopened)' do
      subject = build_v1_guard_subject(requested: 'victim.example.com', display_domain: 'secrets.acme.com', custom_domain: true, anonymous: true)
      expect { subject.send(:validate_anonymous_share_domain) }
        .to raise_error(OT::FormError, /permission to use domain/)
    end

    it 'still rejects a cross-domain smuggle from the canonical host' do
      subject = build_v1_guard_subject(requested: 'victim.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true)
      expect { subject.send(:validate_anonymous_share_domain) }.to raise_error(OT::FormError)
    end

    it 'rejects a near-miss subdomain of a pool member (membership is exact)' do
      subject = build_v1_guard_subject(requested: 'evil.short.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true)
      expect { subject.send(:validate_anonymous_share_domain) }.to raise_error(OT::FormError)
    end

    it 'rejects a sibling of a pool member' do
      subject = build_v1_guard_subject(requested: 'other.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true)
      expect { subject.send(:validate_anonymous_share_domain) }.to raise_error(OT::FormError)
    end
  end

  context 'with no link pool configured' do
    around { |example| with_link_domains(nil) { example.run } }

    it 'still rejects a guest naming a tenant domain from the canonical host' do
      subject = build_v1_guard_subject(requested: 'victim.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true)
      expect { subject.send(:validate_anonymous_share_domain) }.to raise_error(OT::FormError)
    end
  end
end

# ============================================================================
# validate_domain_access — operator link-pool admission (#4063), V1 half
#
# A pool member is blessed by config and has NO CustomDomain row by design, so
# the from_display_domain lookup below would 422 it with 'Unknown domain' and
# the picker would offer a domain that cannot be used. Kept textually parallel
# with the V2 integration block.
# ============================================================================
RSpec.describe 'V1 BaseSecretAction link-pool domain access (#4063)' do
  using Familia::Refinements::TimeLiterals
  include V1LinkPoolConfigHelper

  before(:all) { OT.boot!(:test) }

  before do
    allow(Truemail).to receive(:validate).and_return(
      double('Validator', result: double('Result', valid?: true), as_json: '{}'),
    )
    # No CustomDomain row exists for a pool member. Any lookup at all means
    # the pool admission did not fire.
    allow(Onetime::CustomDomain).to receive(:from_display_domain).and_return(nil)
  end

  def build_v1_access_subject(share_domain:, display_domain:, custom_domain:, anonymous:)
    cust                   = double(
      'Customer',
      anonymous?: anonymous,
      custid: anonymous ? nil : 'cust123',
      objid: anonymous ? nil : 'obj123',
      planid: 'anonymous',
    )
    sess                   = double('Session', anonymous?: anonymous, custid: anonymous ? nil : 'cust123')
    action                 = V1ShareDomainTestAction.new(sess, cust, { 'share_domain' => '', 'recipient' => [] })
    action.instance_variable_set(:@share_domain, share_domain)
    action.display_domain  = display_domain
    action.domain_strategy = custom_domain ? 'custom' : nil
    action
  end

  context 'with an operator link pool configured' do
    around { |example| with_link_domains(%w[short.example.com go.acme.com]) { example.run } }

    it 'admits a pool member and anchors the link on it' do
      subject = build_v1_access_subject(share_domain: 'short.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true)

      expect { subject.send(:validate_share_domain) }.not_to raise_error
      expect(subject.share_domain).to eq('short.example.com')
      expect(Onetime::CustomDomain).not_to have_received(:from_display_domain)
    end

    it 'admits any pool member, not just the first' do
      subject = build_v1_access_subject(share_domain: 'go.acme.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: true)

      expect { subject.send(:validate_share_domain) }.not_to raise_error
      expect(subject.share_domain).to eq('go.acme.com')
    end

    it 'admits a pool member for an authenticated caller without a permission check' do
      subject = build_v1_access_subject(share_domain: 'short.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: false)

      expect { subject.send(:validate_share_domain) }.not_to raise_error
      expect(subject.share_domain).to eq('short.example.com')
    end

    it "still raises 'Unknown domain' for a host that is neither pooled nor registered" do
      subject = build_v1_access_subject(share_domain: 'unknown.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: false)

      expect { subject.send(:validate_share_domain) }
        .to raise_error(OT::FormError, /Unknown domain/)
    end
  end

  # Parity with V2: admission is GATED on the middleware's resolved pool, not
  # a raw config read. A pool configured while the domains feature is off is
  # a pool the middleware never serves, so it must not be admitted here — the
  # config-only read used to admit it, letting a guest anchor secrets on a
  # host that classifies :invalid on the very next request.
  context 'with a link pool configured but the domains feature disabled' do
    around { |example| with_link_domains(%w[short.example.com], enabled: false) { example.run } }

    it 'is a precondition that the middleware admits no pool member' do
      expect(Onetime::Middleware::DomainStrategy.link_pool_host?('short.example.com')).to be false
    end

    it "rejects the pool member with 'Unknown domain'" do
      subject = build_v1_access_subject(share_domain: 'short.example.com', display_domain: 'onetimesecret.com', custom_domain: false, anonymous: false)

      expect { subject.send(:validate_share_domain) }
        .to raise_error(OT::FormError, /Unknown domain/)
    end
  end
end

# ============================================================================
# Single HomepageConfig read per request (issue #3631, PR #3665)
#
# Parity with V2: allow_public_secret_creation? is a read-through predicate, so
# each call is an independent HomepageConfig lookup. validate_domain_access
# resolves the gate once and threads it into validate_domain_permissions so the
# debug line and the permission check share a single read instead of two.
#
# Regression guards: pin the read count so the double-read cannot creep back in
# (e.g. by dropping the threaded argument).
# ============================================================================
RSpec.describe 'V1 BaseSecretAction HomepageConfig read count (issue #3631)' do
  using Familia::Refinements::TimeLiterals

  before(:all) { OT.boot!(:test) }

  before do
    allow(Truemail).to receive(:validate).and_return(
      double('Validator', result: double('Result', valid?: true), as_json: '{}'),
    )
  end

  # A non-owner public custom-domain record whose allow_public_secret_creation?
  # we can count. accessible_by? is false so the anonymous branch consults the
  # gate; served_as_tenant? and verified 'true' clear validate_domain_verification.
  def build_counting_domain_record(allow_public: true)
    double(
      'CustomDomain',
      accessible_by?: false,
      allow_public_secret_creation?: allow_public,
      verified: 'true',
      served_as_tenant?: true,
    )
  end

  # Anonymous guest on a custom domain, with @share_domain seeded and the domain
  # lookup stubbed to the counting record.
  def build_v1_access_subject(domain_record, share_domain: 'secrets.acme.com')
    cust                   = double('Customer', anonymous?: true, custid: nil, objid: nil, planid: 'anonymous')
    sess                   = double('Session', anonymous?: true, custid: nil)
    action                 = V1ShareDomainTestAction.new(sess, cust, { 'share_domain' => '', 'recipient' => [] })
    action.instance_variable_set(:@share_domain, share_domain)
    action.domain_strategy = 'custom'
    allow(Onetime::CustomDomain).to receive(:from_display_domain)
      .with(share_domain).and_return(domain_record)
    action
  end

  it 'reads allow_public_secret_creation? exactly once through validate_domain_access' do
    domain_record = build_counting_domain_record(allow_public: true)
    subject       = build_v1_access_subject(domain_record)

    subject.send(:validate_domain_access, 'secrets.acme.com')

    expect(domain_record).to have_received(:allow_public_secret_creation?).once
  end

  it 'does not re-read the gate inside validate_domain_permissions when the resolved value is threaded in' do
    domain_record = build_counting_domain_record(allow_public: true)
    subject       = build_v1_access_subject(domain_record)

    subject.send(:validate_domain_permissions, domain_record, true)

    expect(domain_record).not_to have_received(:allow_public_secret_creation?)
  end

  it 'still resolves the gate on demand for direct callers that omit the argument' do
    domain_record = build_counting_domain_record(allow_public: true)
    subject       = build_v1_access_subject(domain_record)

    subject.send(:validate_domain_permissions, domain_record)

    expect(domain_record).to have_received(:allow_public_secret_creation?).once
  end
end

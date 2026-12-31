# spec/unit/onetime/utils/domain_parser_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'

# Hostname extraction and comparison are covered in
# try/unit/utils/domain_parser_try.rb.
RSpec.describe Onetime::Utils::DomainParser do
  describe '.cached_parse with a long name' do
    let(:too_long) { "#{'a.' * 5_000}example.com" }

    before { described_class.clear_cache }
    after { described_class.clear_cache }

    it 'refuses the name before PublicSuffix reads it, without repeating it in the message' do
      expect(PublicSuffix).not_to receive(:parse)
      expect { described_class.cached_parse(too_long) }
        .to raise_error(PublicSuffix::DomainInvalid, 'Name is longer than 253 characters')
    end

    it 'parses a name of exactly 253 characters' do
      name = "#{'a.' * 121}example.com"

      expect(name.length).to eq(253)
      expect(described_class.cached_parse(name).domain).to eq('example.com')
    end

    it 'still compares a long name with a domain by its label boundary' do
      expect(described_class.hostname_within_domain?(too_long, 'example.com')).to be true
      expect(described_class.hostname_within_domain?("#{'a.' * 5_000}notexample.com", 'example.com')).to be false
    end
  end

  describe 'the domain lists that are checked with it' do
    let(:too_long) { "#{'a.' * 5_000}example.com" }

    before { expect(PublicSuffix).not_to receive(:parse) }

    it 'refuses the name in a signup allowlist' do
      config = Onetime::CustomDomain::SignupConfig.new

      expect { config.allowed_signup_domains = [too_long] }
        .to raise_error(Onetime::CustomDomain::SignupConfig::InvalidAllowedSignupDomain)
    end

    it 'refuses the name in an SSO allowlist' do
      expect { Onetime::CustomDomain::SsoConfig.normalize_allowed_domains([too_long]) }
        .to raise_error(Onetime::Problem, /longer than 253 characters/)
    end
  end
end

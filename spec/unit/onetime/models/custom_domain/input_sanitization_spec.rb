# spec/unit/onetime/models/custom_domain/input_sanitization_spec.rb
#
# frozen_string_literal: true

# Security regression tests for the domain input validation pipeline.
#
# Finding 1: Null bytes and control characters are rejected before they
#            reach storage or DNS record instructions.
# Finding 2: Trailing dots -- PublicSuffix normalizes these; regression
#            guards.
# Finding 3 (#3841): the canonical-domain overlap guard covers both
#            site.host and features.domains.default, fails closed on
#            unparseable input, and is enforced at the create! write gate.

require 'spec_helper'

RSpec.describe Onetime::CustomDomain, 'input sanitization' do
  # ------------------------------------------------------------------ #
  # Finding 1 — Null bytes and control characters
  # ------------------------------------------------------------------ #
  #
  # PublicSuffix.valid?("example\x00.com", default_rule: nil) => true
  # These are invalid per RFC 952/1123. CustomDomain.valid? must reject
  # them before they reach storage or DNS record instructions.
  # ------------------------------------------------------------------ #

  describe 'DNS wire length limits' do
    ["#{'ü' * 70}.com", "#{(['ü' * 57] * 4).join('.')}.com"].each do |name|
      it "rejects an overlong A-label name in validation: #{name}" do
        expect(described_class.valid?(name)).to be false
      end

      it "rejects an overlong A-label name before creation: #{name}" do
        expect(described_class).not_to receive(:claim_ascii_display_domain)
        expect { described_class.create!(name, 'org-test') }.to raise_error(Onetime::Problem, /DNS name limits/)
      end
    end

    # The TXT challenge record name is "_onetime-challenge-<7 chars>." plus the
    # display domain, 27 bytes longer than the domain itself.
    it 'rejects a name whose TXT challenge record name would exceed 253 bytes, before creation' do
      name = "#{(['a' * 63] * 3).join('.')}.#{'b' * 31}.com" # 227 bytes, challenge 254

      expect(described_class).not_to receive(:claim_ascii_display_domain)
      expect { described_class.create!(name, 'org-test') }
        .to raise_error(Onetime::Problem, 'Domain too long for its TXT validation record')
    end

    it 'accepts a name whose TXT challenge record name is exactly 253 bytes' do
      name = "#{(['a' * 63] * 3).join('.')}.#{'b' * 30}.com" # 226 bytes, challenge 253

      expect(described_class.parse(name, 'org-test').display_domain).to eq(name)
    end

    it 'accepts a Unicode label that fits exactly in 63 wire bytes' do
      expect(described_class.valid?("#{'ü' * 57}.com")).to be true
    end

    # PublicSuffix takes time that grows with the square of the number of
    # labels, and a name can be as long as the request that carries it.
    context 'with a name longer than 253 characters' do
      let(:too_long) { "#{'a.' * 5_000}example.com" }

      it 'answers before PublicSuffix reads the name' do
        %i[valid? parse domain].each { |name| expect(PublicSuffix).not_to receive(name) }

        expect(described_class.valid?(too_long)).to be false
        expect(described_class.base_domain(too_long)).to be_nil
        expect(described_class.default_domain?(too_long)).to be false
        expect { described_class.display_domain(too_long) }
          .to raise_error(Onetime::Problem, 'Domain too long (max: 253)')
      end

      it 'counts the name as an overlap with the site domain, as any name it cannot read' do
        expect(described_class.overlaps_canonical_domain?(too_long)).to be true
      end
    end

    it 'sees the site domain in a name with a long run of characters that the mapping drops' do
      allow(described_class).to receive_messages(canonical_hosts: ['example.com'], anchor_hosts: ['example.com'])

      expect(described_class.overlaps_canonical_domain?("exa#{"\u00AD" * 70}mple.com")).to be true
    end

    it 'accepts a name of exactly 253 characters, with space around it and a trailing dot' do
      name = "#{'a.' * 121}example.com"

      expect(name.length).to eq(253)
      expect(described_class.valid?(name)).to be true
      expect(described_class.valid?(" #{name}. ")).to be true
      expect(described_class.valid?("a#{name}")).to be false
    end

    it 'accepts decomposed Unicode' do
      expect(described_class.valid?("bu\u0308cher.com")).to be true
    end
  end

  describe '.valid?' do
    context 'with null bytes' do
      it 'rejects a domain containing a null byte' do
        expect(described_class.valid?("example\x00.com")).to be false
      end

      it 'rejects a null byte in the subdomain' do
        expect(described_class.valid?("sub\x00domain.example.com")).to be false
      end

      it 'rejects a null byte in the TLD' do
        expect(described_class.valid?("example.co\x00m")).to be false
      end
    end

    context 'with control characters (0x01..0x1F, 0x7F)' do
      it 'rejects SOH (0x01)' do
        expect(described_class.valid?("example\x01.com")).to be false
      end

      it 'rejects TAB (0x09)' do
        expect(described_class.valid?("example\t.com")).to be false
      end

      it 'rejects LF (0x0A)' do
        expect(described_class.valid?("example\n.com")).to be false
      end

      it 'rejects CR (0x0D)' do
        expect(described_class.valid?("example\r.com")).to be false
      end

      it 'rejects US (0x1F)' do
        expect(described_class.valid?("example\x1F.com")).to be false
      end

      it 'rejects DEL (0x7F)' do
        expect(described_class.valid?("example\x7F.com")).to be false
      end
    end

    # A domain name becomes part of links and email. PublicSuffix accepts
    # these because the labels it reads (example.com) are fine.
    context 'with characters that no domain name has' do
      {
        'a double quote' => 'shop" title="x.example.com',
        'a single quote' => "shop'x.example.com",
        'an angle bracket' => 'shop<b>.example.com',
        'a space' => 'shop one.example.com',
        'a slash' => 'shop/one.example.com',
        'a colon and an at sign' => 'links.example.net:@shop.example.com',
        'a question mark' => 'shop?x=.example.com',
        'a hash' => 'shop#.example.com',
        'a backslash' => 'shop\\one.example.com',
        'a percent sign' => 'shop%22.example.com',
        'an ampersand' => 'shop&amp.example.com',
        'an asterisk' => '*.example.com',
        'a quote next to a Unicode letter' => "b\u00FCcher\".example.com",
        'a fullwidth slash, which the IDNA mapping turns into a slash' => "shop\uFF0Fone.example.com",
        'an angle bracket that a combining mark changes in the wire form' => "shop<\u0338one.example.com",
      }.each do |label, name|
        it "rejects #{label}", :aggregate_failures do
          expect(described_class.valid?(name)).to be false
          expect(described_class).not_to receive(:ascii_display_domain_index)
          expect { described_class.parse(name, 'org-test') }.to raise_error(Onetime::Problem)
          # The write gate, for a record that is saved without create!.
          expect { described_class.claim_ascii_display_domain(name, 'domain-test') }
            .to raise_error(Onetime::DomainValidation::AsciiHostname::ConversionError)
        end
      end

      it 'says why the name is refused' do
        expect { described_class.parse('shop/one.example.com', 'org-test') }
          .to raise_error(Onetime::Problem, 'Domain contains characters that are not allowed in a domain name')
      end

      it 'names the characters as the reason only when they are the reason', :aggregate_failures do
        {
          'shop/one.example.com' => described_class::INVALID_CHARACTERS_MESSAGE,
          "shop\uFF0Fone.example.com" => described_class::INVALID_CHARACTERS_MESSAGE,
          'not-a-valid-domain' => described_class::INVALID_NAME_MESSAGE,
          "#{'a' * 64}.com" => described_class::INVALID_NAME_MESSAGE,
          "shop\xFF.com" => described_class::INVALID_NAME_MESSAGE,
        }.each { |name, message| expect(described_class.invalid_name_message(name)).to eq(message), name.inspect }
      end
    end

    context 'with legitimate domains (sanity checks)' do
      it 'accepts upper case, digits, underscores, Unicode and A-labels', :aggregate_failures do
        %w[Shop-1.Example.COM a_b.example.com xn--bcher-kva.example.com].push("b\u00FCcher.example.com").each do |name|
          expect(described_class.valid?(name)).to be(true), name
        end
      end

      it 'accepts a normal domain' do
        expect(described_class.valid?('example.com')).to be true
      end

      it 'accepts a subdomain' do
        expect(described_class.valid?('sub.example.com')).to be true
      end

      it 'accepts a hyphenated domain' do
        expect(described_class.valid?('my-site.example.com')).to be true
      end
    end
  end

  # ------------------------------------------------------------------ #
  # Finding 2 — Trailing dots
  #
  # PublicSuffix.parse normalizes trailing dots, so display_domain and
  # base_domain already return clean output. These are regression guards
  # (expected to pass now).
  # ------------------------------------------------------------------ #

  describe '.display_domain' do
    context 'with trailing dot (regression guard)' do
      it 'returns the domain without a trailing dot' do
        expect(described_class.display_domain('example.com.')).to eq('example.com')
      end

      it 'returns the subdomain without a trailing dot' do
        expect(described_class.display_domain('sub.example.com.')).to eq('sub.example.com')
      end
    end

    context 'with null byte (security finding)' do
      it 'rejects a domain containing a null byte' do
        expect do
          described_class.display_domain("example\x00.com")
        end.to raise_error(Onetime::Problem)
      end
    end
  end

  describe '.base_domain' do
    context 'with trailing dot (regression guard)' do
      it 'returns the base domain without a trailing dot' do
        expect(described_class.base_domain('example.com.')).to eq('example.com')
      end

      it 'normalizes a subdomain with trailing dot to the base domain' do
        expect(described_class.base_domain('sub.example.com.')).to eq('example.com')
      end
    end

    context 'with null byte (security finding)' do
      it 'returns nil for a domain containing a null byte' do
        expect(described_class.base_domain("example\x00.com")).to be_nil
      end
    end
  end

  # ------------------------------------------------------------------ #
  # overlaps_canonical_domain? — must catch trailing-dot variants AND
  # null-byte injection attempts that try to bypass the canonical check.
  # ------------------------------------------------------------------ #

  describe '.overlaps_canonical_domain?' do
    before do
      allow(OT).to receive(:conf).and_return(
        OT::Config.wrap({
          'site' => { 'host' => 'example.com' },
          'features' => { 'domains' => { 'default' => nil, 'link_domains' => nil } },
        }),
      )
    end

    context 'with trailing dot variants of the canonical domain (regression guard)' do
      it 'detects exact canonical domain with trailing dot' do
        expect(described_class.overlaps_canonical_domain?('example.com.')).to be true
      end

      it 'detects a subdomain of the canonical domain with trailing dot' do
        expect(described_class.overlaps_canonical_domain?('sub.example.com.')).to be true
      end
    end

    context 'with null-byte injection bypassing canonical check (security finding)' do
      # The attack: "example\x00.com" has base_domain "example\x00.com"
      # which != "example.com", so overlaps_canonical_domain? currently
      # returns false — the attacker registers the canonical domain.
      it 'detects null-byte variant of the canonical domain' do
        expect(described_class.overlaps_canonical_domain?("example\x00.com")).to be true
      end

      it 'detects null-byte variant in subdomain of canonical domain' do
        expect(described_class.overlaps_canonical_domain?("sub.example\x00.com")).to be true
      end
    end

    context 'with unrelated domains (sanity checks)' do
      it 'returns false for a completely different domain' do
        expect(described_class.overlaps_canonical_domain?('other-site.org')).to be false
      end
    end

    context 'with unparseable input (fail closed)' do
      it 'treats a bare unknown label as overlap' do
        expect(described_class.overlaps_canonical_domain?('not_a_domain')).to be true
      end
    end

    # The DomainStrategy middleware treats features.domains.default as
    # canonical when set, so the guard must cover it too (#3841).
    context 'when features.domains.default differs from site.host' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'example.com' },
            'features' => { 'domains' => { 'default' => 'branded-links.net', 'link_domains' => nil } },
          }),
        )
      end

      it 'detects the default link domain verbatim' do
        expect(described_class.overlaps_canonical_domain?('branded-links.net')).to be true
      end

      it 'detects a subdomain of the default link domain' do
        expect(described_class.overlaps_canonical_domain?('secrets.branded-links.net')).to be true
      end

      it 'still detects the site host' do
        expect(described_class.overlaps_canonical_domain?('sub.example.com')).to be true
      end

      it 'returns false for an unrelated domain' do
        expect(described_class.overlaps_canonical_domain?('other-site.org')).to be false
      end
    end

    context 'when no canonical hosts are configured' do
      before do
        allow(OT).to receive(:conf).and_return(OT::Config.wrap({ 'features' => { 'domains' => { 'default' => nil, 'link_domains' => nil } }, 'site' => { 'host' => nil } }))
      end

      it 'returns false' do
        expect(described_class.overlaps_canonical_domain?('example.com')).to be false
      end
    end

    # #4063 — the registration guard runs two arms with deliberately
    # different reach once an operator link pool exists:
    #   exact match       over the FULL canonical set (pool included)
    #   base-domain sweep over the ANCHORS only
    #
    # Running the base-domain sweep over pool members instead would forbid
    # every customer registration under that base domain forever, which for
    # a link domain on a shared public suffix is far worse than the
    # loosening it replaces.
    context 'with an operator link pool configured (#4063)' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'app.example.net' },
            'features' => {
              'domains' => {
                'default' => 'links.example.net',
                'link_domains' => ['short.example.com', 'go.acme.com'],
              },
            },
          }),
        )
      end

      it 'blocks registration of a pool member verbatim' do
        expect(described_class.overlaps_canonical_domain?('short.example.com')).to be true
      end

      it 'blocks every pool member, not just the first' do
        expect(described_class.overlaps_canonical_domain?('go.acme.com')).to be true
      end

      it 'normalizes case and trailing dots before the exact comparison' do
        expect(described_class.overlaps_canonical_domain?('Short.Example.COM.')).to be true
      end

      # The accepted tradeoff, recorded so it is not "fixed" by a later
      # consistency sweep: a customer MAY register a sibling of an operator
      # link domain.
      it 'permits a sibling of a pool member (no base-domain sweep over the pool)' do
        expect(described_class.overlaps_canonical_domain?('other.example.com')).to be false
      end

      it 'permits a subdomain of a pool member' do
        expect(described_class.overlaps_canonical_domain?('secrets.short.example.com')).to be false
      end

      it 'still runs the base-domain sweep over the anchors' do
        expect(described_class.overlaps_canonical_domain?('secrets.example.net')).to be true
      end
    end

    # The guard compares the names in the form that goes on the wire as
    # well as the form typed. create! registers a name under its wire
    # form, and a lookup that misses the name as typed finds the record by
    # it. A spelling the IDNA mapping turns into a canonical host is
    # therefore that host: registered, its record would answer for it.
    context 'with a spelling that is a canonical host on the wire' do
      # site.host is example.com (the outer before block).
      {
        'a fullwidth letter' => "\uFF45xample.com",
        'fullwidth letters throughout' => "\uFF45\uFF58\uFF41\uFF4D\uFF50\uFF4C\uFF45.com",
        'a soft hyphen' => "exam\u00ADple.com",
        'a zero width space' => "exam\u200Bple.com",
      }.each do |spelling, name|
        it "detects the site host spelled with #{spelling}" do
          expect(described_class.overlaps_canonical_domain?(name)).to be true
        end
      end

      it 'detects a name under the site host base domain spelled with a soft hyphen' do
        expect(described_class.overlaps_canonical_domain?("secrets.exam\u00ADple.com")).to be true
      end

      it 'detects a name under the site host base domain whose label separator is U+3002' do
        expect(described_class.overlaps_canonical_domain?("secrets\u3002example.com")).to be true
      end

      it 'returns false for such a spelling of an unrelated domain' do
        expect(described_class.overlaps_canonical_domain?("\uFF4Fther-site.org")).to be false
      end

      it 'returns false for an unrelated internationalised domain, in both spellings', :aggregate_failures do
        expect(described_class.overlaps_canonical_domain?('bücher.de')).to be false
        expect(described_class.overlaps_canonical_domain?('xn--bcher-kva.de')).to be false
      end

      # Compared as typed only: parse and the ASCII claim refuse a name
      # like this one with the reason (see 'DNS wire length limits' above).
      it 'returns false for an unrelated name that has no wire form' do
        expect(described_class.overlaps_canonical_domain?("#{'ü' * 70}.com")).to be false
      end
    end

    # Boot refuses an anchor configured in Unicode while custom domains are
    # on (Config.validate_domain_anchors!), so the anchor is in A-labels.
    context 'when the site host is an internationalised name' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'xn--bcher-kva.de' },
            'features' => { 'domains' => { 'default' => nil, 'link_domains' => nil } },
          }),
        )
      end

      it 'detects the host in both spellings', :aggregate_failures do
        expect(described_class.overlaps_canonical_domain?('bücher.de')).to be true
        expect(described_class.overlaps_canonical_domain?('xn--bcher-kva.de')).to be true
      end

      it 'detects a name under its base domain in both spellings', :aggregate_failures do
        expect(described_class.overlaps_canonical_domain?('secrets.bücher.de')).to be true
        expect(described_class.overlaps_canonical_domain?('secrets.xn--bcher-kva.de')).to be true
      end
    end

    # PublicSuffix lists an internationalised suffix in Unicode only, so
    # the base domain of a wire name is read from its Unicode spelling.
    # Read from the A-labels, "xn--troms-zua.no" would be the base domain
    # of every name under that suffix.
    context 'when the site host is under an internationalised public suffix' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'app.example.xn--troms-zua.no' },
            'features' => { 'domains' => { 'default' => nil, 'link_domains' => nil } },
          }),
        )
      end

      it 'returns false for another registrable domain under the suffix' do
        expect(described_class.overlaps_canonical_domain?('secrets.customer.tromsø.no')).to be false
      end

      it 'detects the host and a name under its base domain in the Unicode spelling', :aggregate_failures do
        expect(described_class.overlaps_canonical_domain?('app.example.tromsø.no')).to be true
        expect(described_class.overlaps_canonical_domain?('other.example.tromsø.no')).to be true
      end

      # The name is decoded label by label: a label that is no A-label is
      # kept, and the suffix is still read in Unicode.
      it 'detects a name under its base domain that has a label which does not decode' do
        expect(described_class.overlaps_canonical_domain?('xn--z.example.tromsø.no')).to be true
      end
    end

    context 'when features.domains.default differs from site.host and a spelling maps to it' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'example.com' },
            'features' => { 'domains' => { 'default' => 'branded-links.net', 'link_domains' => nil } },
          }),
        )
      end

      it 'detects the default link domain and a name under it', :aggregate_failures do
        expect(described_class.overlaps_canonical_domain?("brand\u00ADed-links.net")).to be true
        expect(described_class.overlaps_canonical_domain?("secrets.brand\u00ADed-links.net")).to be true
      end
    end

    # The two arms keep their reach in the wire form (#4063): the exact
    # match covers the link pool, the base-domain sweep only the anchors.
    context 'with an operator link pool and a spelling that maps to a pool member' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'app.example.net' },
            'features' => {
              'domains' => { 'default' => nil, 'link_domains' => ['short.example.com'] },
            },
          }),
        )
      end

      it 'blocks the pool member itself' do
        expect(described_class.overlaps_canonical_domain?("sh\u00ADort.example.com")).to be true
      end

      it 'permits a sibling of the pool member' do
        expect(described_class.overlaps_canonical_domain?("other.exam\u00ADple.com")).to be false
      end
    end
  end

  # ------------------------------------------------------------------ #
  # default_domain? — exact-match filter used by share_domain handling.
  # Covers BOTH canonical hosts (site.host and features.domains.default)
  # so a split deployment filters its default link domain the same way
  # the DomainStrategy middleware classifies it, while staying narrower
  # than overlaps_canonical_domain? (no base-domain overlap).
  # ------------------------------------------------------------------ #

  describe '.default_domain?' do
    before do
      allow(OT).to receive(:conf).and_return(
        OT::Config.wrap({
          'site' => { 'host' => 'example.com' },
          'features' => { 'domains' => { 'default' => nil } },
        }),
      )
    end

    context 'with only site.host configured' do
      it 'matches the site host exactly' do
        expect(described_class.default_domain?('example.com')).to be true
      end

      it 'normalizes casing' do
        expect(described_class.default_domain?('EXAMPLE.COM')).to be true
      end

      it 'normalizes a trailing dot' do
        expect(described_class.default_domain?('example.com.')).to be true
      end

      it 'does not match a subdomain of the site host (exact match only)' do
        expect(described_class.default_domain?('sub.example.com')).to be false
      end

      it 'does not match an unrelated domain' do
        expect(described_class.default_domain?('other-site.org')).to be false
      end
    end

    context 'when site.host carries a port' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'example.com:443' },
            'features' => { 'domains' => { 'default' => nil } },
          }),
        )
      end

      it 'strips the port before comparing' do
        expect(described_class.default_domain?('example.com')).to be true
      end
    end

    # Split deployment: the site host serves the app while a distinct
    # default link domain serves secret links. Both are canonical for
    # the DomainStrategy middleware, so both must be filtered here.
    context 'when features.domains.default differs from site.host' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'api.example.com' },
            'features' => { 'domains' => { 'default' => 'secrets.example.com' } },
          }),
        )
      end

      it 'matches the default link domain' do
        expect(described_class.default_domain?('secrets.example.com')).to be true
      end

      it 'still matches the site host' do
        expect(described_class.default_domain?('api.example.com')).to be true
      end

      it 'does not match a sibling subdomain (no base-domain overlap)' do
        expect(described_class.default_domain?('other.example.com')).to be false
      end

      it 'does not match the shared base domain' do
        expect(described_class.default_domain?('example.com')).to be false
      end
    end

    context 'when features.domains.default is empty' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'example.com' },
            'features' => { 'domains' => { 'default' => '' } },
          }),
        )
      end

      it 'still matches the site host' do
        expect(described_class.default_domain?('example.com')).to be true
      end

      it 'does not match an unrelated domain' do
        expect(described_class.default_domain?('other-site.org')).to be false
      end
    end

    context 'when no canonical hosts are configured' do
      before do
        allow(OT).to receive(:conf).and_return(OT::Config.wrap({ 'features' => { 'domains' => { 'default' => nil } }, 'site' => { 'host' => nil } }))
      end

      it 'returns false' do
        expect(described_class.default_domain?('example.com')).to be false
      end
    end

    # ---------------------------------------------------------------- #
    # AC6 (#4063) — the highest-value regression fence in the change.
    #
    # process_share_domain (apps/api/v{1,2}/logic/secrets/
    # base_secret_action.rb) returns early WITHOUT setting @share_domain
    # when default_domain? is true. If this predicate saw the operator
    # link pool, every picker selection would be silently discarded and
    # every generated link would re-anchor on the very host LINK_DOMAINS
    # exists to hide. No exception, no log line — the picker looks right
    # and each link is wrong. So: pool members must answer FALSE here
    # while both anchors keep answering TRUE.
    # ---------------------------------------------------------------- #
    context 'with an operator link pool configured (#4063)' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'app.example.net' },
            'features' => {
              'domains' => {
                'default' => 'links.example.net',
                'link_domains' => ['short.example.com', 'go.acme.com'],
              },
            },
          }),
        )
      end

      it 'still matches DEFAULT_DOMAIN while it is absent from the pool' do
        expect(described_class.default_domain?('links.example.net')).to be true
      end

      it 'still matches site.host' do
        expect(described_class.default_domain?('app.example.net')).to be true
      end

      it 'does NOT match a pool member (the selection must survive process_share_domain)' do
        expect(described_class.default_domain?('short.example.com')).to be false
      end

      it 'does not match any pool member, not just the first' do
        expect(described_class.default_domain?('go.acme.com')).to be false
      end

      it 'does not match a pool member in a different case either' do
        expect(described_class.default_domain?('Short.Example.COM')).to be false
      end
    end

    # The canonical-excluded single-tenant install: the operator hides
    # ge-abcd123.eu.otshosted.com from the picker but still anchors links
    # on it when nothing is selected. DEFAULT_DOMAIN is deliberately not
    # required to be a pool member.
    context 'when the pool excludes the default domain entirely (#4063)' do
      before do
        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'ge-abcd123.eu.otshosted.com' },
            'features' => {
              'domains' => { 'link_domains' => ['short.example.com'], 'default' => nil },
            },
          }),
        )
      end

      it 'still anchors on the canonical host' do
        expect(described_class.default_domain?('ge-abcd123.eu.otshosted.com')).to be true
      end

      it 'lets the pool member through as a real share domain' do
        expect(described_class.default_domain?('short.example.com')).to be false
      end
    end

    # Invalid input raises Onetime::Problem out of display_domain (control
    # chars directly, PublicSuffix errors converted); the filter must treat
    # it as "not the default domain", mirroring overlaps_canonical_domain?.
    context 'with invalid input' do
      it 'returns false for input containing control characters' do
        expect(described_class.default_domain?("exam\x00ple.com")).to be false
      end

      it 'returns false for a host without a valid public suffix' do
        expect(described_class.default_domain?('localhost')).to be false
      end
    end
  end

  # ------------------------------------------------------------------ #
  # create! backstop — the write gate enforces the canonical invariant
  # itself, so console/CLI callers can't bypass the endpoint guard (#3841).
  # The guard raises before any Redis access.
  # ------------------------------------------------------------------ #

  describe '.create! canonical backstop' do
    before do
      allow(OT).to receive(:conf).and_return(
        OT::Config.wrap({
          'site' => { 'host' => 'example.com' },
          'features' => { 'domains' => { 'default' => nil, 'link_domains' => nil } },
        }),
      )

      # Spy on the Redis-touching collaborators so we can prove the
      # guard raises before any of them run.
      # rubocop:disable RSpec/VerifiedDoubleReference -- Familia::UniqueIndex
      # is not a real constant in familia 2.12; the string form
      # intentionally skips verification.
      index_double = instance_double('Familia::UniqueIndex', hsetnx: 1)
      # rubocop:enable RSpec/VerifiedDoubleReference
      allow(described_class).to receive(:display_domain_index).and_return(index_double)
      allow(described_class).to receive(:load_by_display_domain)
    end

    it 'rejects the canonical domain verbatim' do
      expect do
        described_class.create!('example.com', 'org-test-001')
      end.to raise_error(Onetime::Problem, /overlaps with the default site domain/)
    end

    it 'rejects a subdomain of the canonical domain' do
      expect do
        described_class.create!('secrets.example.com', 'org-test-001')
      end.to raise_error(Onetime::Problem, /overlaps with the default site domain/)
    end

    it 'raises before any Redis access' do
      expect do
        described_class.create!('example.com', 'org-test-001')
      end.to raise_error(Onetime::Problem)

      expect(described_class).not_to have_received(:load_by_display_domain)
      expect(described_class.display_domain_index).not_to have_received(:hsetnx)
    end

    # A spelling the IDNA mapping turns into the canonical domain is
    # claimed under that domain's name, so it is refused like the name
    # itself, before anything is claimed.
    {
      'the canonical domain spelled with a soft hyphen' => "exam\u00ADple.com",
      'the canonical domain spelled with a fullwidth letter' => "\uFF45xample.com",
      'a subdomain of the canonical domain spelled with a soft hyphen' => "secrets.exam\u00ADple.com",
    }.each do |spelling, name|
      it "rejects #{spelling} before any Redis access" do
        expect(described_class).not_to receive(:claim_ascii_display_domain)
        expect do
          described_class.create!(name, 'org-test-001')
        end.to raise_error(Onetime::Problem, /overlaps with the default site domain/)

        expect(described_class).not_to have_received(:load_by_display_domain)
      end
    end
  end
end

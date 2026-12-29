# spec/unit/onetime/mail/template_escaping_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/mail'
require 'nokogiri'

# Values that reach an HTML email body are escaped where they are written,
# whatever was checked before: a queued message or a stored record can be older
# than the check.
RSpec.describe 'HTML email templates' do
  template_files = Dir[File.join(Onetime::Mail::Templates::Base::TEMPLATE_PATH, '*.html.erb')]

  # Output tags that need no h():
  #   content      the body, rendered from a template of its own
  #   brand_color  a color from the operator's configuration
  #   t(...)       a translation, as long as it interpolates nothing unescaped
  plain_translation = /\At\('[^']+'(?:, \w+: (?:h\(\w+\)|expires_in_(?:hours|days)))*\)\z/

  # One h() call around a name, or around a translation, and nothing after it.
  escaped = /\Ah\((?:\w+|(?:\w+ \|\| )?t\('[^']+'(?:, \w+: \w+)*\))\)\z/

  it 'has templates to read' do
    expect(template_files).not_to be_empty
  end

  template_files.each do |file|
    it "escapes every value in #{File.basename(file)}" do
      unescaped = File.read(file).scan(/<%=-?\s*(.+?)\s*-?%>/m).flatten.reject do |code|
        code.match?(escaped) || %w[content brand_color].include?(code) || code.match?(plain_translation)
      end

      expect(unescaped).to be_empty
    end
  end

  {
    Onetime::Mail::Templates::SecretLink => { sender_email: 'sender@example.com' },
    Onetime::Mail::Templates::IncomingSecret => { memo: 'Note' },
  }.each do |view, extra|
    context "with #{view.name.split('::').last}" do
      def hrefs_and_titles(view, share_domain, extra)
        html = view.new({ secret_key: 'abc123', recipient: 'r@example.com', share_domain: share_domain }.merge(extra)).render_html
        page = Nokogiri::HTML5(html)
        [page.css('a').map { |link| link['href'] }, page.css('a[title]')]
      end

      it 'keeps a quote in the share domain inside the link address', :aggregate_failures do
        hrefs, titled = hrefs_and_titles(view, 'shop" title="x.example.com', extra)

        expect(titled).to be_empty
        expect(hrefs).to include(end_with('shop" title="x.example.com/secret/abc123'))
      end

      it 'links to an ordinary share domain as before (control)' do
        hrefs, = hrefs_and_titles(view, 'shop.example.com', extra)

        expect(hrefs).to include(end_with('://shop.example.com/secret/abc123'))
      end
    end
  end

  it 'escapes a link that carries query parameters, and the address stays the same' do
    link = 'https://example.com/auth/email-login?key=1_a&region=eu'
    html = Onetime::Mail::Templates::MagicLink.new({ email_address: 'r@example.com', magic_link_path: link }).render_html

    expect(html).not_to include('key=1_a&region')
    expect(Nokogiri::HTML5(html).css('a').map { |a| a['href'] }).to include(link)
  end
end

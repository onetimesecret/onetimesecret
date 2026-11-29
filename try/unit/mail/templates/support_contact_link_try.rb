# try/unit/mail/templates/support_contact_link_try.rb
#
# frozen_string_literal: true

# Tests for the "contact support" link in security and account emails
# (email_changed, email_change_requested, member_removed,
# organization_deleted).
#
# These emails used to link to '/support', which has no route and rendered
# Not Found. The link now resolves through Templates::Base.resolve_support_url:
#
#   1. the configured site contact URL (footer Contact link, CONTACT_URL);
#      a site-relative path is joined to the base URI
#   2. else mailto: the brand support email (BRAND_SUPPORT_EMAIL)
#   3. else nil, and the templates omit the link in both html and txt
#
# A leftover CONTACT_URL=/feedback (the removed feedback page) counts as
# unset.

require_relative '../../../support/test_helpers'

OT.boot! :test, false

require 'onetime/mail'
require 'onetime/mail/views/email_changed'
require 'onetime/mail/views/email_change_requested'
require 'onetime/mail/views/member_removed'
require 'onetime/mail/views/organization_deleted'

SCL = Onetime::Mail::Templates unless defined?(SCL)

# Runs the block with the footer Contact link url and brand.support_email set
# as given (nil/'' = unset), then restores OT.conf. Returns the block's value.
def with_contact_conf(contact_url:, support_email:)
  saved     = YAML.load(YAML.dump(OT.conf))
  conf_copy = YAML.load(YAML.dump(saved))
  ui        = ((conf_copy['site'] ||= {})['interface'] ||= {})['ui'] ||= {}
  ui['footer_links'] = {
    'enabled' => true,
    'groups' => [
      { 'name' => 'support', 'i18n_key' => 'web.footer.support',
        'links' => [{ 'text' => 'Contact', 'i18n_key' => 'web.footer.contact', 'url' => contact_url }] },
    ],
  }
  conf_copy['brand'] = (conf_copy['brand'] || {}).merge('support_email' => support_email)
  OT.send(:conf=, conf_copy)
  yield
ensure
  OT.send(:conf=, saved) rescue nil
end

# One instance of each template that carries the contact support link.
def contact_templates
  [
    SCL::EmailChanged.new({ old_email: 'old@example.com', new_email: 'new@example.com' }),
    SCL::EmailChangeRequested.new({ old_email: 'old@example.com', new_email: 'new@example.com' }),
    SCL::MemberRemoved.new({ email_address: 'm@example.com', organization_name: 'Acme', removed_by: 'a@example.com' }),
    SCL::OrganizationDeleted.new({ email_address: 'm@example.com', organization_name: 'Acme', deleted_by: 'o@example.com' }),
  ]
end

# TRYOUTS

## resolve_support_url: an absolute contact URL is used as is
SCL::Base.resolve_support_url(contact_url: 'https://help.example.com/contact', support_email: 's@example.com', baseuri: 'https://ots.example.com')
#=> 'https://help.example.com/contact'

## resolve_support_url: a site-relative contact path is joined to baseuri
SCL::Base.resolve_support_url(contact_url: '/contact', support_email: nil, baseuri: 'https://ots.example.com/')
#=> 'https://ots.example.com/contact'

## resolve_support_url: a protocol-relative or non-http value is ignored in favour of the support email
[
  SCL::Base.resolve_support_url(contact_url: '//evil.example', support_email: 's@example.com', baseuri: 'https://x'),
  SCL::Base.resolve_support_url(contact_url: 'javascript:alert(1)', support_email: 's@example.com', baseuri: 'https://x'),
]
#=> ['mailto:s@example.com', 'mailto:s@example.com']

## resolve_support_url: no contact URL and no support email resolves to nil
SCL::Base.resolve_support_url(contact_url: '  ', support_email: '', baseuri: 'https://x')
#=> nil

## support_label_for shows the address for mailto: and the URL otherwise
[SCL::Base.support_label_for('mailto:s@example.com'), SCL::Base.support_label_for('https://h.example/c'), SCL::Base.support_label_for(nil)]
#=> ['s@example.com', 'https://h.example/c', nil]

## Case 1: configured contact URL wins over the support email, in html and txt
with_contact_conf(contact_url: 'https://help.example.com/contact', support_email: 's@example.com') do
  contact_templates.map do |t|
    [t.support_url,
     t.render_html.include?('href="https://help.example.com/contact"'),
     t.render_text.include?('https://help.example.com/contact')]
  end.uniq
end
#=> [['https://help.example.com/contact', true, true]]

## Case 1b: a relative contact URL renders as an absolute link
with_contact_conf(contact_url: '/contact', support_email: nil) do
  contact_templates.map { |t| t.support_url.end_with?('/contact') && t.support_url.match?(%r{\Ahttps?://}) }.uniq
end
#=> [true]

## Case 2: no contact URL falls back to mailto: the brand support email
with_contact_conf(contact_url: '', support_email: 's@example.com') do
  contact_templates.map do |t|
    [t.support_url,
     t.render_html.include?('href="mailto:s@example.com"'),
     t.render_text.include?('s@example.com')]
  end.uniq
end
#=> [['mailto:s@example.com', true, true]]

## Case 3: neither configured omits the link from html and txt
with_contact_conf(contact_url: '', support_email: nil) do
  contact_templates.map do |t|
    html = t.render_html
    [t.support_url, html.include?('/support'), html.include?('mailto:'), t.render_text.include?('/support')]
  end.uniq
end
#=> [[nil, false, false, false]]

## Case 3: the "Contact Support" anchor is gone from both email-change mails when unset
with_contact_conf(contact_url: nil, support_email: nil) do
  contact_templates.first(2).map do |t|
    contact = I18n.t("email.#{t.send(:template_name)}.contact_support", locale: :en)
    [t.render_html.include?(contact), t.render_text.include?(contact)]
  end.uniq
end
#=> [[false, false]]

## Case 3: the not-you warning itself stays even without a contact link
with_contact_conf(contact_url: nil, support_email: nil) do
  t = contact_templates.first
  t.render_text.include?(I18n.t('email.email_changed.not_you_notice', locale: :en))
end
#=> true

## A leftover /feedback contact URL counts as unset (falls through to the support email)
with_contact_conf(contact_url: '/feedback', support_email: 's@example.com') do
  contact_templates.map(&:support_url).uniq
end
#=> ['mailto:s@example.com']

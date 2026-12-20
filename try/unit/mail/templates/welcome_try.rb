# try/unit/mail/templates/welcome_try.rb
#
# frozen_string_literal: true

# Tests for Onetime::Mail::Templates::Welcome class.
#
# Welcome is used for new user verification emails.
# Required data: email_address, secret
# Optional: baseuri

require_relative '../../../support/test_helpers'

# Load the app
OT.boot! :test, false

# Load the mail module
require 'onetime/mail'

# Data class for mocking secrets (immutable, Ruby 3.2+)
MockWelcomeSecret = Data.define(:identifier)

# Setup mock secret - responds to :identifier method like real Secret objects
@mock_secret = MockWelcomeSecret.new(identifier: 'welcome_verify_key_456')

@valid_data = {
  email_address: 'newuser@example.com',
  secret: @mock_secret
}

# TRYOUTS

## Welcome validates presence of email_address
begin
  Onetime::Mail::Templates::Welcome.new({
    secret: @mock_secret
  })
rescue ArgumentError => e
  e.message
end
#=> 'Email address required'

## Welcome validates presence of secret
begin
  Onetime::Mail::Templates::Welcome.new({
    email_address: 'test@example.com'
  })
rescue ArgumentError => e
  e.message
end
#=> 'Verification path or secret required'

## Welcome accepts valid data without error
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
template.class
#=> Onetime::Mail::Templates::Welcome

## Welcome subject is verification message. With no brand.product_name
## configured, the subject interpolates the neutral NEUTRAL_PRODUCT_NAME
## ('Secure Links') — the legacy site_name tier was retired in #3612.
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
template.subject
#=> 'Confirm your email address for Secure Links'

## Welcome subject interpolates brand.product_name when configured
saved = YAML.load(YAML.dump(OT.conf))
begin
  conf_copy = YAML.load(YAML.dump(saved))
  conf_copy['brand'] = conf_copy['brand'].transform_values { nil }.merge('product_name' => 'Acme Vault')
  OT.send(:conf=, conf_copy)
  template = Onetime::Mail::Templates::Welcome.new(@valid_data)
  template.subject
ensure
  OT.send(:conf=, saved) rescue nil
end
#=> 'Confirm your email address for Acme Vault'

## Welcome recipient_email returns email_address from data
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
template.recipient_email
#=> 'newuser@example.com'

## Welcome verify_uri includes secret key
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
template.verify_uri
#=> '/secret/welcome_verify_key_456'

## Welcome email_address returns data value
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
template.email_address
#=> 'newuser@example.com'

## Welcome baseuri respects data override
data = @valid_data.merge(baseuri: 'https://custom.example.com')
template = Onetime::Mail::Templates::Welcome.new(data)
template.baseuri
#=> 'https://custom.example.com'

## Welcome render_text returns string with verify link
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
template.render_text.include?('/secret/welcome_verify_key_456')
#=> true

## Welcome to_email returns complete hash
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
email = template.to_email(from: 'noreply@example.com')
[email[:to], email[:subject].start_with?('Confirm your email address')]
#=> ['newuser@example.com', true]

## Welcome text body tells a recipient who did not sign up to ignore it,
## before the verification link (Lettermint complaint case, Dec 2026)
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
text = template.render_text
not_you = text.index("If you didn't sign up, you can ignore this email")
[not_you.nil?, not_you.to_i < text.index('/secret/welcome_verify_key_456').to_i]
#=> [false, true]

## Welcome HTML body carries the same line before the verification button
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
html = template.render_html
not_you = html.index('If you didn&#39;t sign up, you can ignore this email') || html.index("If you didn't sign up, you can ignore this email")
[not_you.nil?, not_you.to_i < html.index('/secret/welcome_verify_key_456').to_i]
#=> [false, true]

## Welcome text body no longer opens as a welcome message
template = Onetime::Mail::Templates::Welcome.new(@valid_data)
template.render_text.include?('Welcome to')
#=> false

## Welcome accepts verification_path for full mode (no secret required)
full_mode_data = {
  email_address: 'fullmode@example.com',
  verification_path: 'https://example.com/verify-account?key=abc123',
  baseuri: 'https://example.com'
}
template = Onetime::Mail::Templates::Welcome.new(full_mode_data)
template.verification_url
#=> 'https://example.com/verify-account?key=abc123'

## Welcome render_text uses verification_path in full mode
full_mode_data = {
  email_address: 'fullmode@example.com',
  verification_path: 'https://example.com/verify-account?key=xyz789',
  baseuri: 'https://example.com'
}
template = Onetime::Mail::Templates::Welcome.new(full_mode_data)
template.render_text.include?('verify-account?key=xyz789')
#=> true

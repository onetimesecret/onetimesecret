# spec/integration/all/mail/template_rendering_spec.rb
#
# frozen_string_literal: true

# Integration tests for email template rendering with i18n.
#
# These tests verify that email templates:
# 1. Render without errors (both text and HTML)
# 2. Contain expected translated content (no raw translation keys)
# 3. Properly interpolate variables
# 4. Generate complete email hashes via to_email
#
# Run with: pnpm run test:rspec spec/integration/all/mail/template_rendering_spec.rb

require 'spec_helper'
require 'onetime/mail/views/base'
require 'onetime/mail/views/secret_link'
require 'onetime/mail/views/welcome'
require 'onetime/mail/views/password_request'
require 'onetime/mail/views/incoming_secret'
require 'onetime/mail/views/secret_revealed'
require 'onetime/mail/views/expiration_warning'
require 'onetime/mail/views/new_login_alert'
require 'onetime/mail/views/mfa_enabled'
require 'onetime/mail/views/mfa_disabled'
require 'onetime/mail/views/sign_in_methods_removed'
require 'onetime/mail/views/password_changed'
require 'onetime/mail/views/role_changed'
require 'onetime/mail/views/member_removed'
require 'onetime/mail/views/organization_deleted'
# Billing templates only define their classes when billing is enabled (each
# view wraps its class in `if Onetime.billing_config.enabled?`). Requiring
# them here is a no-op when billing is off, and the example group that uses
# them is gated on the same flag below.
require 'onetime/mail/views/trial_expiring'
require 'onetime/mail/views/subscription_changed'

RSpec.describe 'Email Template Rendering', type: :integration do
  # Load locale files for i18n translations
  # This mimics the SetupI18n initializer behavior
  before(:all) do
    # Add JSON backend support
    I18n::Backend::Simple.include(Onetime::Initializers::SetupI18n::JsonBackend) unless I18n::Backend::Simple.include?(Onetime::Initializers::SetupI18n::JsonBackend)

    # Configure I18n
    I18n.available_locales = [:en]
    I18n.default_locale = :en

    # Clear and reload locale files (merged single-file format)
    I18n.load_path.clear
    locale_files = Dir[File.join(ENV['ONETIME_HOME'] || Onetime::HOME, 'generated/locales/*.json')]
    locale_files.each { |file| I18n.load_path << file }
    I18n.backend.reload!
  end

  # Common test data
  let(:test_email) { 'recipient@example.com' }
  let(:sender_email) { 'sender@example.com' }
  let(:secret_key) { 'abc123xyz' }
  let(:from_address) { 'noreply@onetimesecret.com' }

  # Helper to check for raw translation keys in rendered output
  def contains_raw_translation_key?(text)
    # Match patterns like:
    # - "email.xxx.key" (raw key)
    # - "Translation missing:" (I18n fallback message)
    text.match?(/\bemail\.[a-z_]+\.[a-z_]+\b/i) ||
      text.include?('Translation missing:')
  end

  describe Onetime::Mail::Templates::SecretLink do
    let(:data) do
      {
        secret_key: secret_key,
        recipient: test_email,
        sender_email: sender_email,
        share_domain: nil
      }
    end
    let(:template) { described_class.new(data) }

    describe '#render_text' do
      it 'renders without error' do
        expect { template.render_text }.not_to raise_error
      end

      it 'returns non-empty content' do
        expect(template.render_text).to be_a(String)
        expect(template.render_text).not_to be_empty
      end

      it 'contains expected translated phrases' do
        text = template.render_text
        expect(text).to include('sent you a secret')
        expect(text).to include('link will only work once')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_text)).to be false
      end

      it 'interpolates sender_email in content' do
        expect(template.render_text).to include(sender_email)
      end

      it 'interpolates secret_key in URI' do
        expect(template.render_text).to include("/secret/#{secret_key}")
      end
    end

    describe '#render_html' do
      it 'renders without error' do
        expect { template.render_html }.not_to raise_error
      end

      it 'returns non-empty content' do
        expect(template.render_html).to be_a(String)
        expect(template.render_html).not_to be_empty
      end

      it 'contains HTML structure' do
        html = template.render_html
        expect(html).to include('<!DOCTYPE')
        expect(html).to include('<html')
        expect(html).to include('</html>')
      end

      it 'contains expected translated phrases' do
        html = template.render_html
        expect(html).to include('sent you a secret')
        expect(html).to include('link will only work once')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_html)).to be false
      end
    end

    describe '#subject' do
      it 'returns translated subject with interpolated sender_email' do
        expect(template.subject).to include(sender_email)
        expect(template.subject).to include('sent you a secret')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.subject)).to be false
      end
    end

    describe '#to_email' do
      let(:email_hash) { template.to_email(from: from_address) }

      it 'returns a hash with all required keys' do
        expect(email_hash).to include(:to, :from, :subject, :text_body, :html_body)
      end

      it 'has non-nil string values for all fields' do
        expect(email_hash[:to]).to eq(test_email)
        expect(email_hash[:from]).to eq(from_address)
        expect(email_hash[:subject]).to be_a(String)
        expect(email_hash[:text_body]).to be_a(String)
        expect(email_hash[:html_body]).to be_a(String)
      end
    end
  end

  describe Onetime::Mail::Templates::Welcome do
    let(:mock_secret) do
      double('Secret', identifier: 'verify123')
    end
    let(:data) do
      {
        email_address: test_email,
        secret: mock_secret,
        product_name: 'Test Product'
      }
    end
    let(:template) { described_class.new(data) }

    describe '#render_text' do
      it 'renders without error' do
        expect { template.render_text }.not_to raise_error
      end

      it 'contains expected translated phrases' do
        text = template.render_text
        expect(text).to include('Confirm your email address')
        expect(text).to include("If you didn't sign up, you can ignore this email")
        expect(text).to include('verify')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_text)).to be false
      end

      it 'interpolates email_address' do
        expect(template.render_text).to include(test_email)
      end

      it 'interpolates product_name' do
        expect(template.render_text).to include('Test Product')
      end
    end

    describe '#render_html' do
      it 'renders without error' do
        expect { template.render_html }.not_to raise_error
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_html)).to be false
      end
    end

    describe '#subject' do
      it 'returns translated subject with product_name' do
        expect(template.subject).to include('Confirm your email address for')
        expect(template.subject).to include('Test Product')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.subject)).to be false
      end
    end

    describe '#to_email' do
      let(:email_hash) { template.to_email(from: from_address) }

      it 'returns a hash with all required keys' do
        expect(email_hash).to include(:to, :from, :subject, :text_body, :html_body)
      end

      it 'has correct recipient' do
        expect(email_hash[:to]).to eq(test_email)
      end
    end
  end

  describe Onetime::Mail::Templates::PasswordRequest do
    let(:mock_secret) do
      double('Secret', key: 'reset456', identifier: 'reset456')
    end
    let(:data) do
      {
        email_address: test_email,
        secret: mock_secret,
        display_domain: 'example.com',
        product_name: 'Test App'
      }
    end
    let(:template) { described_class.new(data) }

    describe '#render_text' do
      it 'renders without error' do
        expect { template.render_text }.not_to raise_error
      end

      it 'contains expected translated phrases' do
        text = template.render_text
        expect(text).to include('reset your password')
        expect(text).to include('ignore this email')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_text)).to be false
      end

      it 'interpolates email_address' do
        expect(template.render_text).to include(test_email)
      end

      it 'interpolates product_name' do
        expect(template.render_text).to include('Test App')
      end

      it 'includes forgot path with secret key' do
        expect(template.render_text).to include('/forgot/reset456')
      end
    end

    describe '#render_html' do
      it 'renders without error' do
        expect { template.render_html }.not_to raise_error
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_html)).to be false
      end
    end

    describe '#subject' do
      it 'returns translated subject with display_domain' do
        expect(template.subject).to include('Reset')
        expect(template.subject).to include('password')
        expect(template.subject).to include('example.com')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.subject)).to be false
      end
    end

    describe '#to_email' do
      let(:email_hash) { template.to_email(from: from_address) }

      it 'returns a hash with all required keys' do
        expect(email_hash).to include(:to, :from, :subject, :text_body, :html_body)
      end

      it 'has correct recipient' do
        expect(email_hash[:to]).to eq(test_email)
      end
    end
  end

  describe Onetime::Mail::Templates::IncomingSecret do
    let(:data) do
      {
        secret_key: 'incoming789',
        share_domain: nil,
        recipient: test_email,
        memo: 'Important document'
      }
    end
    let(:template) { described_class.new(data) }

    describe '#render_text' do
      it 'renders without error' do
        expect { template.render_text }.not_to raise_error
      end

      it 'contains expected translated phrases' do
        text = template.render_text
        expect(text).to include('received a')
        expect(text).to include('secret')
        expect(text).to include('link will only work once')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_text)).to be false
      end

      it 'includes memo when provided' do
        expect(template.render_text).to include('Important document')
      end

      it 'includes secret path' do
        expect(template.render_text).to include('/secret/incoming789')
      end
    end

    describe '#render_html' do
      it 'renders without error' do
        expect { template.render_html }.not_to raise_error
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_html)).to be false
      end
    end

    describe '#subject' do
      it 'returns translated subject' do
        expect(template.subject).to include('received a secret')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.subject)).to be false
      end
    end

    describe '#to_email' do
      let(:email_hash) { template.to_email(from: from_address) }

      it 'returns a hash with all required keys' do
        expect(email_hash).to include(:to, :from, :subject, :text_body, :html_body)
      end

      it 'has correct recipient' do
        expect(email_hash[:to]).to eq(test_email)
      end
    end

    context 'without memo' do
      let(:data) do
        {
          secret_key: 'incoming789',
          recipient: test_email,
          memo: nil
        }
      end

      it 'renders without error when memo is nil' do
        expect { template.render_text }.not_to raise_error
        expect { template.render_html }.not_to raise_error
      end
    end
  end

  describe Onetime::Mail::Templates::SecretRevealed do
    let(:data) do
      {
        recipient: test_email,
        secret_shortid: 'short123',
        revealed_at: Time.now.utc.iso8601
      }
    end
    let(:template) { described_class.new(data) }

    describe '#render_text' do
      it 'renders without error' do
        expect { template.render_text }.not_to raise_error
      end

      it 'contains expected translated phrases' do
        text = template.render_text
        expect(text).to include('was viewed')
        expect(text).to include('automated notification')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_text)).to be false
      end

      it 'includes secret shortid' do
        expect(template.render_text).to include('short123')
      end
    end

    describe '#render_html' do
      it 'renders without error' do
        expect { template.render_html }.not_to raise_error
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_html)).to be false
      end
    end

    describe '#subject' do
      it 'returns translated subject' do
        expect(template.subject).to include('was viewed')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.subject)).to be false
      end
    end

    describe '#to_email' do
      let(:email_hash) { template.to_email(from: from_address) }

      it 'returns a hash with all required keys' do
        expect(email_hash).to include(:to, :from, :subject, :text_body, :html_body)
      end

      it 'has correct recipient' do
        expect(email_hash[:to]).to eq(test_email)
      end
    end
  end

  describe Onetime::Mail::Templates::ExpirationWarning do
    let(:secret_shortid) { 'a1b2c3d4' }
    let(:data) do
      {
        recipient: test_email,
        secret_shortid: secret_shortid,
        expires_at: Time.now.to_i + 3600 # 1 hour from now
      }
    end
    let(:template) { described_class.new(data) }

    describe '#render_text' do
      it 'renders without error' do
        expect { template.render_text }.not_to raise_error
      end

      it 'contains expected translated phrases' do
        text = template.render_text
        expect(text).to include('expire')
        expect(text).to include('permanently deleted')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_text)).to be false
      end

      it 'interpolates time_remaining' do
        text = template.render_text
        expect(text).to match(/\d+\s+(hour|minute|day)/)
      end

      # An account notification: the short id names the secret and the link
      # is the sign-in-only recent-secrets page. No receipt or secret
      # identifier (both bearer capabilities) and no path built from one.
      it 'names the secret and links to the recent-secrets page, with no identifier path' do
        text = template.render_text
        expect(text).to include('/recent')
        expect(text).to include(secret_shortid)
        expect(text).not_to include('/secret/')
        expect(text).not_to include('/receipt/')
      end
    end

    describe '#render_html' do
      it 'renders without error' do
        expect { template.render_html }.not_to raise_error
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.render_html)).to be false
      end

      it 'links to the recent-secrets page and shows the short id' do
        html = template.render_html
        expect(html).to include('/recent')
        expect(html).to include(secret_shortid)
        expect(html).not_to include('/secret/')
        expect(html).not_to include('/receipt/')
      end
    end

    describe '#subject' do
      it 'returns translated subject about expiration' do
        expect(template.subject).to include('expire')
      end

      it 'contains no raw translation keys' do
        expect(contains_raw_translation_key?(template.subject)).to be false
      end
    end

    describe '#to_email' do
      let(:email_hash) { template.to_email(from: from_address) }

      it 'returns a hash with all required keys' do
        expect(email_hash).to include(:to, :from, :subject, :text_body, :html_body)
      end

      it 'has correct recipient' do
        expect(email_hash[:to]).to eq(test_email)
      end
    end
  end

  describe 'Template validation' do
    # Note: Template classes take a hash as the first positional argument
    it 'SecretLink requires secret_key' do
      expect { Onetime::Mail::Templates::SecretLink.new({ recipient: 'a@b.com', sender_email: 's@b.com' }) }
        .to raise_error(ArgumentError, /Secret key required/)
    end

    it 'SecretLink requires recipient' do
      expect { Onetime::Mail::Templates::SecretLink.new({ secret_key: 'abc', sender_email: 's@b.com' }) }
        .to raise_error(ArgumentError, /Recipient required/)
    end

    it 'SecretLink requires sender_email' do
      expect { Onetime::Mail::Templates::SecretLink.new({ secret_key: 'abc', recipient: 'a@b.com' }) }
        .to raise_error(ArgumentError, /Sender email required/)
    end

    it 'Welcome requires email_address' do
      expect { Onetime::Mail::Templates::Welcome.new({ secret: double('s', identifier: 'x') }) }
        .to raise_error(ArgumentError, /Email address required/)
    end

    it 'Welcome requires verification_path or secret' do
      expect { Onetime::Mail::Templates::Welcome.new({ email_address: 'a@b.com' }) }
        .to raise_error(ArgumentError, /Verification path or secret required/)
    end

    it 'PasswordRequest requires email_address' do
      expect { Onetime::Mail::Templates::PasswordRequest.new({ secret: double('s', key: 'x') }) }
        .to raise_error(ArgumentError, /Email address required/)
    end

    it 'PasswordRequest requires reset_password_path or secret' do
      expect { Onetime::Mail::Templates::PasswordRequest.new({ email_address: 'a@b.com' }) }
        .to raise_error(ArgumentError, /Reset password path or secret required/)
    end

    it 'IncomingSecret requires secret_key' do
      expect { Onetime::Mail::Templates::IncomingSecret.new({ recipient: 'a@b.com' }) }
        .to raise_error(ArgumentError, /Secret key required/)
    end

    it 'IncomingSecret requires recipient' do
      expect { Onetime::Mail::Templates::IncomingSecret.new({ secret_key: 'abc123' }) }
        .to raise_error(ArgumentError, /Recipient required/)
    end

    it 'SecretRevealed requires recipient' do
      expect { Onetime::Mail::Templates::SecretRevealed.new({ secret_shortid: 'abc' }) }
        .to raise_error(ArgumentError, /Recipient email required/)
    end

    it 'SecretRevealed requires secret_shortid' do
      expect { Onetime::Mail::Templates::SecretRevealed.new({ recipient: 'a@b.com' }) }
        .to raise_error(ArgumentError, /Secret shortid required/)
    end

    it 'ExpirationWarning requires recipient' do
      expect { Onetime::Mail::Templates::ExpirationWarning.new({ secret_shortid: 'abc', expires_at: Time.now.to_i }) }
        .to raise_error(ArgumentError, /Recipient required/)
    end

    it 'ExpirationWarning requires secret_shortid' do
      expect { Onetime::Mail::Templates::ExpirationWarning.new({ recipient: 'a@b.com', expires_at: Time.now.to_i }) }
        .to raise_error(ArgumentError, /Secret short id required/)
    end

    # The previous job version queued the short id under secret_key. Such a
    # message is refused (EmailWorker rejects an ArgumentError to the DLQ
    # without retrying) rather than sent.
    it 'ExpirationWarning refuses the previous secret_key payload' do
      expect { Onetime::Mail::Templates::ExpirationWarning.new({ recipient: 'a@b.com', secret_key: 'abc12345', expires_at: Time.now.to_i }) }
        .to raise_error(ArgumentError, /Secret short id required/)
    end

    it 'ExpirationWarning requires expires_at' do
      expect { Onetime::Mail::Templates::ExpirationWarning.new({ recipient: 'a@b.com', secret_shortid: 'abc' }) }
        .to raise_error(ArgumentError, /Expiration time required/)
    end
  end

  describe 'Custom domain handling' do
    it 'SecretLink uses share_domain when provided' do
      template = Onetime::Mail::Templates::SecretLink.new({
        secret_key: 'abc',
        recipient: 'a@b.com',
        sender_email: 's@b.com',
        share_domain: 'custom.example.com'
      })
      expect(template.render_text).to match(%r{https?://custom\.example\.com/secret/abc})
    end

    # The expiration warning is an account notification: its link is the
    # sign-in page on the canonical host, whatever domain the secret was
    # shared from. Nothing sends share_domain for it any more; a payload that
    # still carries one does not move the link.
    it 'ExpirationWarning links to the canonical host even when share_domain is present' do
      template = Onetime::Mail::Templates::ExpirationWarning.new({
        recipient: 'a@b.com',
        secret_shortid: 'abc',
        expires_at: Time.now.to_i + 3600,
        share_domain: 'custom.example.com'
      })
      expect(template.recent_uri).to eq("#{template.baseuri}/recent")
      expect(URI.parse(template.recent_uri).host).not_to eq('custom.example.com')
    end
  end

  describe 'Locale support' do
    it 'templates default to en locale' do
      template = Onetime::Mail::Templates::SecretLink.new({
        secret_key: 'abc',
        recipient: 'a@b.com',
        sender_email: 's@b.com'
      })
      expect(template.locale).to eq('en')
    end

    it 'templates accept custom locale' do
      template = Onetime::Mail::Templates::SecretLink.new(
        { secret_key: 'abc', recipient: 'a@b.com', sender_email: 's@b.com' },
        locale: 'es'
      )
      expect(template.locale).to eq('es')
    end
  end

  # Data-driven coverage for the account, security, and billing notification
  # templates. These share the same contract, so rather than a hand-written
  # block per class they run through one shared example group. Adding a new
  # template to the fixtures below is all it takes to cover it — the intent is
  # that future notification templates get render regression protection for
  # free instead of shipping with i18n keys but no rendered-output test.
  shared_examples 'a rendered notification template' do |template_class, sample_data|
    subject(:template) { template_class.new(sample_data) }

    describe '#render_text' do
      it 'renders without error and returns non-empty content' do
        expect { template.render_text }.not_to raise_error
        expect(template.render_text).to be_a(String)
        expect(template.render_text).not_to be_empty
      end

      it 'contains no raw translation keys or missing-translation markers' do
        expect(contains_raw_translation_key?(template.render_text)).to be(false)
      end
    end

    describe '#render_html' do
      it 'renders without error and returns non-empty content' do
        expect { template.render_html }.not_to raise_error
        expect(template.render_html).to be_a(String)
        expect(template.render_html).not_to be_empty
      end

      it 'contains no raw translation keys or missing-translation markers' do
        expect(contains_raw_translation_key?(template.render_html)).to be(false)
      end
    end

    describe '#to_email' do
      let(:email_hash) { template.to_email(from: from_address) }

      it 'returns a complete email hash with string subject and bodies' do
        expect(email_hash).to include(:to, :from, :subject, :text_body, :html_body)
        expect(email_hash[:to]).to eq(test_email)
        expect(email_hash[:subject]).to be_a(String)
        expect(email_hash[:subject]).not_to be_empty
        expect(email_hash[:text_body]).to be_a(String)
        expect(email_hash[:text_body]).not_to be_empty
        expect(email_hash[:html_body]).to be_a(String)
        expect(email_hash[:html_body]).not_to be_empty
      end
    end
  end

  describe 'Account and security notification templates' do
    {
      Onetime::Mail::Templates::NewLoginAlert => {
        email_address: 'recipient@example.com',
        device_info: 'Chrome on macOS',
        location: 'US',
        login_at: '2024-01-15T10:30:00Z',
      },
      Onetime::Mail::Templates::MfaEnabled => {
        email_address: 'recipient@example.com',
        enabled_at: '2024-01-15T10:30:00Z',
      },
      Onetime::Mail::Templates::MfaDisabled => {
        email_address: 'recipient@example.com',
        disabled_at: '2024-01-15T10:30:00Z',
      },
      Onetime::Mail::Templates::SignInMethodsRemoved => {
        email_address: 'recipient@example.com',
        removed: %w[sso passkeys two_factor password api_key connected_apps],
        removed_at: '2024-01-15T10:30:00Z',
      },
      Onetime::Mail::Templates::PasswordChanged => {
        email_address: 'recipient@example.com',
        changed_at: '2024-01-15T10:30:00Z',
      },
      Onetime::Mail::Templates::RoleChanged => {
        email_address: 'recipient@example.com',
        organization_name: 'Acme Inc',
        old_role: 'member',
        new_role: 'admin',
      },
      Onetime::Mail::Templates::MemberRemoved => {
        email_address: 'recipient@example.com',
        organization_name: 'Acme Inc',
        removed_by: 'admin@example.com',
      },
      Onetime::Mail::Templates::OrganizationDeleted => {
        email_address: 'recipient@example.com',
        organization_name: 'Acme Inc',
        deleted_by: 'admin@example.com',
      },
    }.each do |template_class, sample_data|
      describe template_class do
        it_behaves_like 'a rendered notification template', template_class, sample_data
      end
    end

    it 'SignInMethodsRemoved lists what was removed and nothing else' do
      template = Onetime::Mail::Templates::SignInMethodsRemoved.new({
        email_address: test_email,
        removed: %w[two_factor sso unknown],
        removed_at: '2024-01-15T10:30:00Z',
      })

      [template.render_text, template.render_html].each do |body|
        expect(body).to include('SSO sign-in connections', 'Two-factor authentication and recovery codes')
        expect(body).not_to include('Passkeys')
        expect(body).not_to include('The password')
        expect(body).not_to include('unknown')
      end
    end

    it 'NewLoginAlert splits the login timestamp into date and time' do
      template = Onetime::Mail::Templates::NewLoginAlert.new({
        email_address: test_email,
        device_info: 'Chrome on macOS',
        location: 'US',
        login_at: '2024-01-15T10:30:00Z',
      })
      expect(template.login_at_date).to eq('January 15, 2024')
      expect(template.login_at_time).to eq('10:30 UTC')
    end

    it 'NewLoginAlert falls back to the raw value for an unparseable timestamp' do
      template = Onetime::Mail::Templates::NewLoginAlert.new({
        email_address: test_email,
        device_info: 'Chrome on macOS',
        location: 'US',
        login_at: 'not-a-timestamp',
      })
      expect(template.login_at_date).to eq('not-a-timestamp')
      expect(template.login_at_time).to eq('')
    end
  end

  # Billing notification templates define their classes only when billing is
  # enabled (see the `if Onetime.billing_config.enabled?` guard in each view),
  # mirroring the try-tests. Build the group only when billing is on so the
  # class constants below are guaranteed to exist; otherwise skip entirely.
  if OT.billing_config.enabled?
    describe 'Billing notification templates' do
      {
        Onetime::Mail::Templates::TrialExpiring => {
          email_address: 'recipient@example.com',
          plan_name: 'Pro',
          trial_ends_at: '2024-01-20T00:00:00Z',
          days_remaining: 3,
        },
        Onetime::Mail::Templates::SubscriptionChanged => {
          email_address: 'recipient@example.com',
          old_plan: 'Basic',
          new_plan: 'Pro',
          effective_date: '2024-01-15T10:30:00Z',
        },
      }.each do |template_class, sample_data|
        describe template_class do
          it_behaves_like 'a rendered notification template', template_class, sample_data
        end
      end
    end
  end
end

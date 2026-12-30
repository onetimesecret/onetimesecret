# apps/web/auth/spec/integration/full/signup_domain_id_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# Customer#signup_domain_id after a password sign-up in full mode (#4980).
#
# after_create_account (config/hooks/account.rb) records the custom domain the
# sign-up was made on, as simple mode does (AccountAPI's CreateAccount). It is
# written when the record is created and cannot be worked out later. A sign-up
# on the canonical host and one with an invitation leave it blank.
#
# Drives POST /auth/create-account through the mounted application, so the
# domain comes from the Host header and DomainStrategy's classification.
# The readers of the value are covered in backfill_tenant_issuer_spec.rb and
# audit_tenant_email_domains_spec.rb.
#
# Run with full-sqlite or full-pg-agnostic.
# =============================================================================

require_relative '../../spec_helper'

RSpec.describe 'signup_domain_id after a full-mode password sign-up (#4980)', type: :integration do
  include_context 'domains enabled'

  let(:run_id) { SecureRandom.hex(6) }
  let(:email) { "signup-domain-#{run_id}@example.com" }
  let(:password) { 'TestPassword123!' }
  let(:fixtures) { [] }

  # spec_helper.rb empties the auth database after every example.
  after do
    fixtures.reverse_each do |record|
      record.destroy! if record.respond_to?(:exists?) && record.exists?
    rescue StandardError => ex
      warn "[signup_domain_id spec] cleanup failed: #{ex.class}: #{ex.message}"
    end
  end

  let(:owner) do
    Onetime::Customer.new(email: "owner-#{run_id}@test.local").tap do |cust|
      cust.save
      fixtures << cust
    end
  end

  let(:organization) do
    Onetime::Organization.create!("Signup Domain Org #{run_id}", owner, "contact-#{run_id}@test.local")
      .tap { |org| fixtures << org }
  end

  # A custom domain that has opted in to sign-up (off by default, ADR-024).
  let(:custom_domain) do
    host   = "signup-domain-#{run_id}.example.com"
    domain = Onetime::CustomDomain.new(display_domain: host, org_id: organization.org_id)
    domain.save
    Onetime::CustomDomain.display_domain_index.put(host, domain.domainid)
    fixtures << domain
    fixtures << Onetime::CustomDomain::SignupConfig.create!(
      domain_id: domain.identifier, enabled: true, signup_enabled: true,
    )
    domain
  end

  def sign_up_on(host, extra = {})
    header 'Host', host
    response = csrf_json_post('/auth/create-account', { login: email, password: password }.merge(extra))
    expect(response.status).to eq(200), "sign-up on #{host} answered #{response.status}: #{response.body[0, 300]}"

    # The status is the same for a duplicate address, so the record is the proof.
    customer = Onetime::Customer.find_by_email(email)
    expect(customer).not_to be_nil
    fixtures << customer
    customer
  end

  it 'stores the identifier of the custom domain the sign-up was made on', :aggregate_failures do
    customer = sign_up_on(custom_domain.display_domain)

    expect(customer.provisioning_origin).to eq('domain_signup')
    expect(customer.signup_domain_id).to eq(custom_domain.identifier)
  end

  it 'leaves it blank for a sign-up on the canonical host', :aggregate_failures do
    customer = sign_up_on(canonical_host)

    expect(customer.provisioning_origin).to eq('canonical_signup')
    expect(customer.signup_domain_id.to_s).to eq('')
  end

  # An operator can point the default or a link host at a domain that is
  # registered already. Boot only warns, the record stays, and the host is
  # canonical from then on.
  it 'leaves it blank on a canonical host that has a custom domain record', :aggregate_failures do
    host = custom_domain.display_domain
    # Undone by the shared context, which sets the domains config again before
    # each example and puts the original back after the last one.
    OT.conf.get('features')['domains'] = OT.conf.get('features.domains').merge('default' => host)
    Onetime::Middleware::DomainStrategy.initialize_from_config
    expect(Onetime::CustomDomain.from_display_domain(host)&.identifier).to eq(custom_domain.identifier)

    customer = sign_up_on(host)

    expect(customer.provisioning_origin).to eq('canonical_signup')
    expect(customer.signup_domain_id.to_s).to eq('')
  end

  it 'leaves it blank for a sign-up with an invitation, also on a custom domain', :aggregate_failures do
    invitation = Onetime::OrganizationMembership.create_invitation!(
      organization: organization, email: email, inviter: owner, role: 'member',
    )

    customer = sign_up_on(custom_domain.display_domain, invite_token: invitation.token)

    expect(customer.provisioning_origin).to eq('invite')
    expect(customer.signup_domain_id.to_s).to eq('')
  ensure
    invitation&.destroy_with_index_cleanup!
  end
end

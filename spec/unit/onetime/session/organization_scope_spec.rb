# spec/unit/onetime/session/organization_scope_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/session/organization_scope'

RSpec.describe Onetime::Session::OrganizationScope do
  let(:owner_org) { instance_double(Onetime::Organization, objid: 'org-owner') }
  let(:other_org) { instance_double(Onetime::Organization, objid: 'org-other') }
  let(:domain) { instance_double(Onetime::CustomDomain, org_id: 'org-owner', identifier: 'dom-1') }

  def customer(signup_domain_id)
    instance_double(Onetime::Customer, signup_domain_id: signup_domain_id)
  end

  it 'limits nothing with no custom domain', :aggregate_failures do
    [described_class.new([]), described_class.new(nil), described_class::UNRESTRICTED].each do |scope|
      expect(scope).not_to be_restricted
      expect(scope.admits_id?('org-other')).to be(true)
      expect(scope.admits_id?(nil)).to be(true)
      expect(scope.account_wide?(customer(nil))).to be(true)
    end
  end

  it 'admits only the organization that owns the domain', :aggregate_failures do
    scope = described_class.new([domain])

    expect(scope.admits?(owner_org)).to be(true)
    expect(scope.admits?(other_org)).to be(false)
    expect(scope.admits?(nil)).to be(false)
    expect(scope.admits_id?('')).to be(false)
  end

  it 'admits no organization when the domain has no owner' do
    orphan = instance_double(Onetime::CustomDomain, org_id: nil, identifier: 'dom-2')
    expect(described_class.new([orphan]).admits_id?(nil)).to be(false)
  end

  it 'admits no organization when two domains have different owners', :aggregate_failures do
    second = instance_double(Onetime::CustomDomain, org_id: 'org-other', identifier: 'dom-2')
    scope  = described_class.new([domain, second])

    expect(scope.admits?(owner_org)).to be(false)
    expect(scope.admits?(other_org)).to be(false)
    expect(scope.account_wide?(customer('dom-1'))).to be(false)
  end

  it 'admits nothing on a host with no record', :aggregate_failures do
    scope = described_class.new([nil])

    expect(scope).to be_restricted
    expect(scope.admits?(owner_org)).to be(false)
    expect(scope.account_wide?(customer('dom-1'))).to be(false)
  end

  it 'allows account-wide operations only to an account created on the domain', :aggregate_failures do
    scope = described_class.new([domain])

    expect(scope.account_wide?(customer('dom-1'))).to be(true)
    expect(scope.account_wide?(customer('dom-2'))).to be(false)
    expect(scope.account_wide?(customer(nil))).to be(false)
    expect(scope.account_wide?(nil)).to be(false)
  end

  describe '.from_context' do
    it 'uses the published scope' do
      scope = described_class.new([domain])
      expect(described_class.from_context(session_scope: scope, scope_domains: [])).to be(scope)
    end

    it 'judges a context without one by its domains' do
      expect(described_class.from_context(scope_domains: [domain]).admits?(other_org)).to be(false)
    end

    it 'limits nothing without a context' do
      expect(described_class.from_context(nil)).not_to be_restricted
    end
  end
end

# spec/cli/customers_show_command_spec.rb
#
# frozen_string_literal: true

# CLI adapter tests for the sign-up provenance that `bin/ots customers show`
# prints: provisioning_origin and signup_domain_id. The provider-switch runbook
# (docs/runbooks/sso-provider-switch.md) decides from them whether an account
# may be purged, so a blank field must not look like one that was not read.
#
# Customer resolution and the organization list are the Show op's job; it is
# stubbed here.
#
# Run: tests/lanes/run unit --only spec/cli/customers_show_command_spec.rb

require_relative 'cli_spec_helper'

require 'onetime/cli/customers/show_command'

RSpec.describe 'customers show: sign-up provenance', type: :cli do
  let(:op_class) { Auth::Operations::Customers::Show }
  let(:origin) { nil }
  let(:domain_id) { nil }

  let(:customer) do
    Onetime::Customer.new(
      email: 'member@example.com', role: 'customer',
      provisioning_origin: origin, signup_domain_id: domain_id
    )
  end

  before do
    mock_ot_boot
    allow_any_instance_of(Onetime::CLI::CustomersShowCommand).to receive_messages(
      boot_application!: nil, resolve_customer: customer, lookup_account_id: nil,
    )
    result = op_class::Result.new(customer: customer, organizations: [], rodauth_admin_url: nil)
    allow(op_class).to receive(:new).and_return(instance_double(op_class, call: result))
    allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('dom-1')
      .and_return(instance_double(Onetime::CustomDomain, display_domain: 'secrets.example.com'))
    allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('dom-gone').and_return(nil)
  end

  def text
    run_cli_command_quietly('customers', 'show', 'member@example.com')[:stdout]
  end

  def json
    JSON.parse(run_cli_command_quietly('customers', 'show', 'member@example.com', '--json')[:stdout])
  end

  context 'with both fields set' do
    let(:origin) { 'domain_signup' }
    let(:domain_id) { 'dom-1' }

    it 'prints them, with the hostname of the domain', :aggregate_failures do
      expect(text).to match(/provisioning_origin: +domain_signup$/)
      expect(text).to match(/signup_domain_id: +dom-1 \(secrets\.example\.com\)$/)
      expect(json).to include(
        'provisioning_origin' => 'domain_signup',
        'signup_domain_id' => 'dom-1',
        'signup_domain' => 'secrets.example.com',
      )
    end
  end

  context 'with a domain that has been removed' do
    let(:origin) { 'sso_jit' }
    let(:domain_id) { 'dom-gone' }

    it 'keeps the identifier and says that the domain is not found', :aggregate_failures do
      expect(text).to match(/signup_domain_id: +dom-gone \(domain not found\)$/)
      expect(json).to include('signup_domain_id' => 'dom-gone', 'signup_domain' => nil)
    end
  end

  context 'with both fields blank' do
    it 'says that they are blank', :aggregate_failures do
      expect(text).to match(/provisioning_origin: +\(blank\)$/)
      expect(text).to match(/signup_domain_id: +\(blank\)$/)
      expect(json).to include('provisioning_origin' => nil, 'signup_domain_id' => nil, 'signup_domain' => nil)
    end
  end

  context 'when no customer is found' do
    before do
      result = op_class::Result.new(customer: nil, organizations: [], rodauth_admin_url: nil)
      allow(op_class).to receive(:new).and_return(instance_double(op_class, call: result))
    end

    it 'gives an error and no provenance', :aggregate_failures do
      expect(json.keys).to eq(['error'])
      expect(last_exit_code).to eq(1)
      expect(text).not_to include('provisioning_origin')
    end
  end
end

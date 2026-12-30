# spec/integration/simple/api_v2_accounts_off_spec.rb
#
# frozen_string_literal: true

require_relative '../integration_spec_helper'
require_relative '../../support/customer_session_failure_matrix'

# See spec/support/shared_examples/api_v2_accounts_off_examples.rb.
RSpec.describe 'API v2 with AUTH_ENABLED=false in simple auth mode', type: :integration do
  include_context 'auth_rack_test'
  include CustomerSessionFailureMatrix

  let(:matrix_password) { 'Accounts-Off-1234!' }

  before(:all) { Onetime.boot! :test }
  # Later groups in this process use the registry's mounts without a rebuild.
  after(:all) do
    Onetime::Application::Registry.reset!
    Onetime::Application::Registry.prepare_application_registry
  end

  def sign_in! = establish_simple_matrix_session!

  it_behaves_like 'API v2 with accounts off'
end

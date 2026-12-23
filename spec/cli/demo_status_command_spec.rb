# spec/cli/demo_status_command_spec.rb
#
# frozen_string_literal: true

require_relative 'cli_spec_helper'

RSpec.describe Onetime::CLI::DemoStatusCommand, type: :cli do
  before { mock_ot_boot }

  it 'reports the default off state without a datastore lookup' do
    allow(Onetime).to receive(:demo_mode).and_return(Onetime::DemoMode.from_env({}))
    expect(JSON.parse(run_cli_command('demo', 'status')[:stdout])).to eq('enabled' => false)
  end

  it 'reports allowed domains and distinguishes an absent job from a successful run' do
    mode = Onetime::DemoMode.from_env('DEMO_MODE' => 'true', 'MAIL_ALLOWED_DOMAINS' => 'example.dev')
    allow(Onetime).to receive(:demo_mode).and_return(mode)
    allow(Onetime::Jobs::JobRun).to receive_messages(scheduler: { 'alive' => true, 'started_at' => 42 }, read: nil)
    allow(mock_redis_client).to receive(:get).with('demo:purge:last_success').and_return(nil)
    expect(JSON.parse(run_cli_command('demo', 'status')[:stdout])).to include(
      'enabled' => true,
      'mail_allowed_domains' => ['example.dev'],
      'schedule' => 'not_scheduled',
      'last_success_at' => nil,
      'purge_overdue' => true,
    )
  end
end

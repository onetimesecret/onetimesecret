# apps/api/domains/spec/integration/simple/domain_incoming_delete_spec.rb
#
# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'integration', 'integration_spec_helper')

RSpec.describe 'Changing the Incoming configuration an owner reviewed', type: :integration do
  include Rack::Test::Methods
  include CsrfTestHelpers
  include ConcurrentConfigWriterHelpers

  def app
    @rack_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) { Onetime.boot! :test }

  let(:suffix) { SecureRandom.hex(8) }
  let(:password) { SecureRandom.hex(16) }
  let(:model) { Onetime::CustomDomain::IncomingConfig }
  let(:owner) do
    Onetime::Customer.new(email: "incoming-#{suffix}@test.local").tap do |customer|
      customer.update_passphrase(password)
      customer.verified = 'true'
      customer.role     = 'customer'
      customer.save
    end
  end
  let(:organization) { Onetime::Organization.create!("Incoming #{suffix}", owner, "contact-#{suffix}@test.local") }
  let(:domain) { Onetime::CustomDomain.create!("incoming-#{suffix}.example.com", organization.objid) }
  let(:path) { "/api/domains/#{domain.extid}/incoming-config" }

  before do
    reset_csrf_token
    csrf_post '/auth/login', { login: owner.email, password: password }
    reset_csrf_token
    model.create!(domain_id: domain.identifier, memo_label: 'Ticket', max_ttl: 300)
  end

  after do
    model.delete_for_domain!(domain.identifier)
    domain.destroy!
    organization.destroy!
    owner.destroy!
  end

  def read_config
    header 'Content-Type', nil
    get path
    expect(last_response.status).to eq(200)
    JSON.parse(last_response.body).fetch('record')
  end

  def confirm_delete(revision)
    header 'X-CSRF-Token', ensure_csrf_token
    header 'Content-Type', 'application/json'
    header 'Accept', 'application/json'
    delete path, JSON.generate(revision: revision)
  end

  def expect_conflict
    expect(last_response.status).to eq(422)
    expect(JSON.parse(last_response.body)['error_type']).to eq('conflict')
  end

  it 'rejects a stale recipient list and accepts the addition after review' do
    alpha, beta, gamma = %w[alpha beta gamma].map { |name| { name: name, email: "#{name}@example.com" } }
    csrf_put path, { enabled: false, recipients: [alpha] }
    first  = read_config
    second = read_config

    csrf_put path, { enabled: false, recipients: [alpha, beta], revision: first.fetch('revision') }
    expect(last_response.status).to eq(200)
    csrf_put path, { enabled: false, recipients: [alpha, gamma], revision: second.fetch('revision') }
    expect_conflict
    current = read_config
    expect(current.fetch('recipients').map { |r| r['name'] }).to eq(%w[alpha beta])

    csrf_put path, { enabled: false, recipients: [alpha, beta, gamma], revision: current.fetch('revision') }
    expect(last_response.status).to eq(200)
    csrf_put path, { memo_label: 'Case' }
    expect(last_response.status).to eq(200)
    expect(read_config.fetch('recipients').map { |r| r['name'] }).to eq(%w[alpha beta gamma])
  end

  it 'distinguishes the first recipient save from replacing or recreating settings' do
    original = read_config
    model.delete_for_domain!(domain.identifier)
    addition = { enabled: false, recipients: [{ name: 'Alpha', email: 'alpha@example.com' }] }
    csrf_put path, addition.merge(revision: original.fetch('revision'))
    expect_conflict
    csrf_put path, addition.merge(revision: nil)
    expect(last_response.status).to eq(200)
    csrf_put path, { enabled: false, recipients: [], revision: nil }
    expect_conflict
    expect(read_config.fetch('recipients').first.fetch('name')).to eq('Alpha')
  end

  it 'leaves a replacement intact and accepts a fresh confirmation' do
    original = read_config
    model.delete_for_domain!(domain.identifier)
    model.create!(domain_id: domain.identifier, memo_label: 'Replacement', max_ttl: 600,
      recipients: [{ name: 'Gamma', email: 'gamma@example.com' }])
    confirm_delete(original['revision'])
    expect_conflict
    current = read_config
    expect(current).to include('memo_label' => 'Replacement', 'max_ttl' => 600)
    expect(current['recipients'].first['name']).to eq('Gamma')
    confirm_delete(current.fetch('revision'))
    expect(last_response.status).to eq(200)
    expect(model.exists_for_domain?(domain.identifier)).to be(false)
  end

  it 'distinguishes a recreation with identical contents and timestamps' do
    original = read_config
    model.delete_for_domain!(domain.identifier)
    model.create!(domain_id: domain.identifier, memo_label: 'Ticket', max_ttl: 300)
    model.update_for_domain!(domain.identifier) do |record|
      record.created = original['created_at']
      record.updated = original['updated_at']
    end
    confirm_delete(original['revision'])
    expect_conflict
    expect(model.exists_for_domain?(domain.identifier)).to be(true)
  end

  it 'checks the version again when a writer wins during the watched delete' do
    original = read_config
    changed  = false
    allow_any_instance_of(model).to receive(:destroy!).and_wrap_original do |destroy|
      unless changed
        changed = true
        write_config_concurrently(model, domain.identifier, enabled: 'true')
      end
      destroy.call
    end

    confirm_delete(original['revision'])
    expect_conflict
    expect(read_config['enabled']).to be(true)
  end

  it 'reports a conflict instead of a missing domain after a concurrent removal' do
    original = read_config
    model.delete_for_domain!(domain.identifier)
    confirm_delete(original.fetch('revision'))
    expect_conflict
  end

  it 'keeps a plain DELETE working for older clients' do
    csrf_delete path
    expect(last_response.status).to eq(200)
    expect(model.exists_for_domain?(domain.identifier)).to be(false)
  end

  it 'rejects a blank revision instead of treating it as an older client' do
    confirm_delete('')
    expect_conflict
    expect(model.exists_for_domain?(domain.identifier)).to be(true)
  end

  it 'accepts an unchanged record without a stored generation' do
    model.update_for_domain!(domain.identifier) { |record| record.generation = nil }
    confirm_delete(read_config.fetch('revision'))
    expect(last_response.status).to eq(200)
    expect(model.exists_for_domain?(domain.identifier)).to be(false)
  end

  it 'uses the new revision returned by a settings-only save' do
    original = read_config
    csrf_put path, { memo_label: 'Updated' }
    expect(last_response.status).to eq(200)
    saved = JSON.parse(last_response.body).fetch('record')
    confirm_delete(original['revision'])
    expect_conflict
    expect(read_config['memo_label']).to eq('Updated')
    confirm_delete(saved.fetch('revision'))
    expect(last_response.status).to eq(200)
  end
end

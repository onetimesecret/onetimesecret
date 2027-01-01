# frozen_string_literal: true

require_relative '../spec_helper'

RSpec.describe RodauthTestHelper do
  let(:db) { create_test_database }

  after { db.disconnect }

  it 'configures a minimal login app without Rodauth warnings' do
    expect { create_rodauth_app(db: db) }.not_to output.to_stderr
  end

  it 'lets an example provide its own domain' do
    app = create_rodauth_app(db: db) { domain 'custom.example.org' }
    expect(app.rodauth.new(app.new(Rack::MockRequest.env_for('/'))).domain).to eq('custom.example.org')
  end

  it 'halts a second login in a minimal app' do
    app = create_rodauth_app(db: db)
    auth = app.rodauth.new(app.new(Rack::MockRequest.env_for('/login')))
    expect(catch(:halt) { auth.already_logged_in }).to eq([403, {}, []])
  end
end

RSpec.describe ProductionConfigHelper do
  include ProductionConfigHelper

  it 'propagates a failed cleanup instead of continuing with stale data' do
    client = double('Valkey')
    allow(Familia).to receive(:dbclient).and_return(client)
    allow(client).to receive(:flushdb).and_raise(Redis::CannotConnectError, 'test outage')

    expect { flush_test_database }.to raise_error(Redis::CannotConnectError, 'test outage')
  end

  it 'refuses to flush outside the test service' do
    allow(Familia).to receive(:uri).and_return(URI('redis://127.0.0.1:6379/0'))
    expect(Familia).not_to receive(:dbclient)

    expect { flush_test_database }.to raise_error(/Refusing to flush/)
  end

  it 'refuses a different worker database on the same test service' do
    wrong_db = (ENV.fetch('LANES_DATASTORE_DB', '0').to_i + 1) % 65_536
    allow(Familia).to receive(:uri).and_return(Familia.normalize_uri("redis://127.0.0.1:2163/#{wrong_db}"))
    expect(Familia).not_to receive(:dbclient)

    expect { flush_test_database }.to raise_error(/Refusing to flush/)
  end
end

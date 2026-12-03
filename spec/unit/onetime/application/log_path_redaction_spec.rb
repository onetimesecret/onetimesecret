# spec/unit/onetime/application/log_path_redaction_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'semantic_logger'

RSpec.describe Onetime::Application::LogPathRedaction do
  def event(message, payload = nil)
    log = SemanticLogger::Log.new('Otto', :info)
    log.message = message
    log.payload = payload
    log
  end

  it 'rewrites the path in an Otto fallback line and keeps the event' do
    # Otto.structured_log falls back to one formatted string when the
    # logger's level methods take an optional payload (SemanticLogger).
    log = event('[Otto] Expected error in request -- ' \
                '{method: "GET", path: "/api/v2/receipt/bearer-receipt-value", error: "Onetime::MissingSecret"}')

    expect(described_class.call(log)).to be(true)
    expect(log.message).to include('path: "/api/v2/receipt/[REDACTED]"')
    expect(log.message).not_to include('bearer-receipt-value')
  end

  it 'rewrites structured payload paths, using the method for static actions' do
    log = event('Expected error in request',
      { method: 'POST', path: '/api/v2/secret/conceal', path_info: '/invite/bearer-secret-value' })

    described_class.call(log)

    expect(log.payload).to include(path: '/api/v2/secret/conceal', path_info: '/invite/[REDACTED]')
  end

  it 'redacts capability paths inside full URLs in error text' do
    log = event('fail', { error: 'GET https://example.com/forgot/bearer-secret-value failed' })

    described_class.call(log)

    expect(log.payload[:error]).to eq('GET https://example.com/forgot/[REDACTED] failed')
  end

  it 'leaves lines without capability routes unchanged' do
    log = event('[Otto] Route matched -- {path: "/api/v2/status"}')

    described_class.call(log)

    expect(log.message).to eq('[Otto] Route matched -- {path: "/api/v2/status"}')
  end

  it 'is installed on the Otto logger' do
    saved    = [Otto.logger, Otto.debug, Familia.logger]
    instance = Onetime::Initializers::SetupLoggers.allocate
    loggers  = { 'Familia' => SemanticLogger['Familia'], 'Otto' => SemanticLogger['Otto'] }
    allow(instance).to receive(:configure_familia_sample_rate)

    instance.send(:configure_external_loggers, loggers)

    expect(Otto.logger.filter).to be(described_class)
  ensure
    Otto.logger, Otto.debug, Familia.logger = saved
  end
end

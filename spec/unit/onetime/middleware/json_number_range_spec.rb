# spec/unit/onetime/middleware/json_number_range_spec.rb
#
# frozen_string_literal: true

# Run: tests/lanes/run unit --only spec/unit/onetime/middleware/json_number_range_spec.rb

require 'spec_helper'
require 'rack/parser'
require 'onetime/application/middleware_stack'

RSpec.describe Onetime::Middleware::JsonNumberRange, :aggregate_failures do
  let(:seen) { [] }
  let(:downstream) do
    lambda do |env|
      seen << env['rack.request.form_hash']
      [200, {}, ['ok']]
    end
  end
  let(:stack) do
    parsers = Onetime::Application::MiddlewareStack.instance_variable_get(:@parsers)
    Rack::Parser.new(described_class.new(downstream), parsers: parsers)
  end

  def call(body, type: 'application/json', method: 'POST')
    stack.call(Rack::MockRequest.env_for('/any', method: method, input: body).merge('CONTENT_TYPE' => type))
  end

  {
    'an exponent that the parser keeps as a BigDecimal' => '1e999999999',
    'a negative number with such an exponent' => '-1e999999999',
    'an exponent just out of the range of a Float' => '1e309',
    'a negative number just out of range' => '-1e309',
    'a BigDecimal just out of range' => "1.#{'1' * 40}e309",
    'an integer with too many digits' => '9' * 310,
    'a decimal with too many digits' => "#{'9' * 310}.5",
  }.each do |name, number|
    it "refuses #{name}" do
      status, headers, body = call(%({"secret":{"length":#{number}}}))

      expect(status).to eq(400)
      expect(headers).to include('content-type' => 'application/json', 'cache-control' => 'private, no-store')
      expect(JSON.parse(body.join)).to eq('message' => 'Invalid JSON request body')
      expect(seen).to be_empty
    end
  end

  it 'finds the number at any place in the body' do
    [
      '1e999999999',
      '[1,[2,[1e999999999]]]',
      '{"a":[{"b":"text"},{"c":[null,true,1e999999999]}]}',
      "#{'[' * 20_000}1e999999999#{']' * 20_000}",
    ].each do |body|
      expect(call(body).first).to eq(400)
    end
  end

  it 'refuses it with a charset, another letter case and any method' do
    expect(call('[1e999999999]', type: 'Application/JSON; charset=utf-8').first).to eq(400)
    expect(call('[1e999999999]', method: 'GET').first).to eq(400)
  end

  it 'passes numbers in range on unchanged' do
    body = '{"ttl":3600,"f":1.5,"max":1.7976931348623157e308,"small":1e-999999999,"zero":0e999999999,' \
           '"digits":12345678901234567890123,"long":1234567890.12345678901234567890}'

    expect(call(body).first).to eq(200)
    expect(seen).to eq([Familia::JsonSerializer.parse(body)])
  end

  it 'passes text that looks like such a number' do
    expect(call('{"secret":{"secret":"1e999999999"}}').first).to eq(200)
    expect(call('secret[length]=1e999999999', type: 'application/x-www-form-urlencoded').first).to eq(200)
    expect(seen.length).to eq(2)
  end

  it 'passes a request without a parsed body' do
    expect(call('').first).to eq(200)
    expect(call('1e999999999', type: 'text/plain').first).to eq(200)
  end
end

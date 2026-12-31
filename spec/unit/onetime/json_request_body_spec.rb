# spec/unit/onetime/json_request_body_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/json_request_body'

RSpec.describe Onetime::JsonRequestBody do
  def arrays(depth) = "#{'[' * depth}1#{']' * depth}"
  def objects(depth) = "#{'{"a":' * depth}1#{'}' * depth}"

  let(:limit) { described_class::MAX_NESTING }

  it 'has the depth limit that Rack has for form and query parameters' do
    expect(limit).to eq(Rack::Utils.param_depth_limit)
  end

  it 'counts levels as JSON.parse does with max_nesting' do
    [arrays(limit), objects(limit)].each do |body|
      expect(described_class.parse(body)).to eq(JSON.parse(body, max_nesting: limit))
    end
    [arrays(limit + 1), objects(limit + 1)].each do |body|
      expect { JSON.parse(body, max_nesting: limit) }.to raise_error(JSON::NestingError)
      expect { described_class.parse(body) }.to raise_error(Familia::SerializerError, /deeper than/)
    end
  end

  it 'finds the deep value behind shallow ones' do
    body = %({"a":1,"b":[1,2,{"c":#{arrays(limit)}}]})
    expect { described_class.parse(body) }.to raise_error(Familia::SerializerError, /deeper than/)
  end

  # The time that Oj needs grows with the square of the depth.
  it 'refuses a body that is too deep before Oj reads it' do
    allow(Familia::JsonSerializer).to receive(:parse)
    [arrays(100_000), '[' * 100_000, '{"a":' * 100_000].each do |body|
      expect { described_class.parse(body) }.to raise_error(Familia::SerializerError, /deeper than/)
    end
    expect(Familia::JsonSerializer).not_to have_received(:parse)
  end

  it 'does not count brackets in a string or a comment' do
    many = '[{' * 100
    ["[\"#{many}\"]", "[\"\\\"#{many}\"]", "[1/*\"#{many}*/]", "[1//\"#{many}\n]"].each do |body|
      expect(described_class.parse(body)).to eq(Familia::JsonSerializer.parse(body))
    end
  end

  # Each opener would hide the levels after it if the check read on where Oj
  # does not.
  ['/*"*/', "//\"\n", "//\"\r", "//\"\f", '/***/', '/*/ "*/', '"\\\\",', '"\\"/*",'].each do |opener|
    it "counts the levels after #{opener.inspect}" do
      body = "[#{opener}#{arrays(limit)}]"
      expect(Familia::JsonSerializer.parse(body)).to be_an(Array)
      expect { described_class.parse(body) }.to raise_error(Familia::SerializerError, /deeper than/)
    end
  end

  # Oj goes on after such a slash, and reads the text before it again each time.
  it 'refuses a slash that starts no comment before Oj reads it' do
    allow(Familia::JsonSerializer).to receive(:parse)
    ['/', '/ ' * 50_000, "[#{'/ ' * 50_000}", '[1,/x', '{"a":1}/'].each do |body|
      expect { described_class.parse(body) }.to raise_error(Familia::SerializerError, /starts no comment/)
    end
    expect(Familia::JsonSerializer).not_to have_received(:parse)
  end

  it 'leaves an unterminated string or comment to Oj' do
    allow(Familia::JsonSerializer).to receive(:parse).and_return(:from_oj)
    ['"', '["\\', '/*', '/*' * 1_000, '\\"' * 1_001].each do |body|
      expect(described_class.parse(body)).to eq(:from_oj)
    end
  end

  it 'does not limit how many values a body has' do
    expect(described_class.parse(JSON.generate((1..1_000).map { |n| { 'n' => [n] } })).size).to eq(1_000)
  end

  it 'does not quote the body in the error' do
    expect { described_class.parse(%({"sensitive-key":#{arrays(limit)}})) }
      .to raise_error(Familia::SerializerError) { |ex| expect(ex.message).not_to include('sensitive') }
  end

  it 'parses everything else as Familia::JsonSerializer does' do
    ['', 'null', 'false', '3', '"text"', '{"a":1.5}'].each do |body|
      expect(described_class.parse(body)).to eq(Familia::JsonSerializer.parse(body))
    end
    expect { described_class.parse('{"a":') }.to raise_error(Familia::SerializerError)
  end
end

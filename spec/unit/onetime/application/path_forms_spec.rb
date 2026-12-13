# spec/unit/onetime/application/path_forms_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/application/path_forms'
require 'onetime/middleware/registry'

# PathForms predicts the paths the normalizers below a check hand on. These
# examples run the real middleware, configured as the registry mounts it, and
# require the path each stack delivers, and the path Otto then routes, to be
# among the predicted forms. A check that judges every form then judges the
# path the application routes.
RSpec.describe Onetime::Application::PathForms do
  # The PATH_INFO the named registry components, in that order, hand to the
  # application.
  def delivered_path(names, path)
    echo             = ->(env) { [200, {}, [env['PATH_INFO']]] }
    app              = names.reverse.reduce(echo) do |inner, name|
      config = Onetime::Middleware::Registry.fetch(name)
      config[:klass].new(inner, **(config[:options] || {}))
    end
    env              = Rack::MockRequest.env_for('/')
    env['PATH_INFO'] = path.dup
    app.call(env)[2].first
  end

  paths = [
    '/au%00th/login',
    '/auth%%32%66login',
    '/%%36%31uth/login',
    '/x/../health/advanced',
    '/x/%2e%2e/colonel',
    '/auth/sso/../login',
    '/auth/sso/%2e%2e/login',
    '/x\\..\\auth/login',
    '/%252e%252e/auth/login',
    '/au%FFth/login',
    '/secret/a%2fb',
    '/auth/login',
    '/',
  ]

  stacks = {
    'the Security order (UTF8Sanitizer, then PathTraversal)' => %w[UTF8Sanitizer PathTraversal],
    'PathTraversal before UTF8Sanitizer' => %w[PathTraversal UTF8Sanitizer],
  }

  stacks.each do |label, names|
    context "with #{label}" do
      paths.each do |path|
        it "predicts the path delivered for #{path.inspect} and the path Otto routes", :aggregate_failures do
          delivered = delivered_path(names, path).b
          forms     = described_class.forms(path)

          expect(forms).to include(delivered)
          expect(forms).to include(Otto::Utils.normalize_path(delivered).b)
        end
      end
    end
  end

  describe '.forms' do
    it 'lists the raw path first' do
      expect(described_class.forms('/x/../colonel').first).to eq('/x/../colonel')
    end

    it 'reaches the path the encodings hide', :aggregate_failures do
      expect(described_class.forms('/au%00th/login')).to include('/auth/login')
      expect(described_class.forms('/auth%%32%66login')).to include('/auth/login')
      expect(described_class.forms('/%%36%31uth/login')).to include('/auth/login')
      expect(described_class.forms('/x/../colonel')).to include('/colonel')
    end

    it 'raises TooComplex when the forms outgrow the byte budget' do
      expect { described_class.forms("/#{'%FF' * 1300}%00") }.to raise_error(described_class::TooComplex, /bytes/)
    end

    it 'raises TooComplex for a path longer than MAX_PATH_BYTES' do
      expect { described_class.forms("/#{'a' * described_class::MAX_PATH_BYTES}") }
        .to raise_error(described_class::TooComplex, /longer/)
    end

    it 'raises TooComplex when the forms are still changing after MAX_ROUNDS' do
      stub_const("#{described_class}::MAX_ROUNDS", 1)

      expect { described_class.forms('/%%36%31uth/login') }.to raise_error(described_class::TooComplex, /rounds/)
    end

    it 'judges an ordinary long path with encoded slashes' do
      path = "/secret/#{'a%2Fb' * 300}"

      expect(described_class.forms(path)).to include(path, "/secret/#{'a/b' * 300}")
    end

    it 'propagates a normalizer error instead of dropping the form' do
      allow(described_class::UTF8_SANITIZERS.first).to receive(:call).and_raise(ArgumentError, 'boom')

      expect { described_class.forms('/auth/login') }.to raise_error(ArgumentError, 'boom')
    end
  end

  describe '.forms_in' do
    it 'computes the forms of a path once per request env' do
      env = {}
      allow(described_class).to receive(:forms).and_call_original

      2.times { described_class.forms_in(env, '/x/../colonel') }

      expect(described_class).to have_received(:forms).once
    end

    it 'raises a memoized failure again without recomputing' do
      env  = {}
      path = "/#{'%FF' * 1300}%00"
      allow(described_class).to receive(:forms).and_call_original

      2.times { expect { described_class.forms_in(env, path) }.to raise_error(described_class::TooComplex) }

      expect(described_class).to have_received(:forms).once
    end
  end

  describe '.all? and .any?' do
    it 'refuses an exemption one form escapes' do
      expect(described_class.all?({}, '/auth/sso/../login') { |p| p.start_with?('/auth/sso/') }).to be(false)
    end

    it 'grants an exemption every form keeps' do
      expect(described_class.all?({}, '/auth/sso/google/callback') { |p| p.start_with?('/auth/sso/') }).to be(true)
    end

    it 'applies a restriction any form reaches' do
      expect(described_class.any?({}, '/x/../health/advanced') { |p| p.start_with?('/health/') }).to be(true)
    end
  end
end

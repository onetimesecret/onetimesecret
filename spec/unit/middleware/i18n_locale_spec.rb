# spec/unit/middleware/i18n_locale_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'middleware/i18n_locale'

RSpec.describe Middleware::I18nLocale do
  let(:seen) { {} }
  let(:app) do
    ->(env) do
      seen[:env]  = env['otto.locale']
      seen[:i18n] = I18n.locale
      [200, {}, []]
    end
  end
  let(:available) { [:en, :de, :fr_CA, :fr_FR, :it_IT] }
  let(:fallback_locale) { { 'fr' => %w[fr_FR fr_CA en] } }

  # I18n's locales are process-global. The default of a process that has not
  # booted the app may not be among its available locales, which the setter
  # refuses, so the restore runs without that check.
  around do |example|
    saved                  = [I18n.available_locales, I18n.default_locale]
    strict                 = I18n.enforce_available_locales
    I18n.available_locales = available
    I18n.default_locale    = :en
    example.run
  ensure
    I18n.enforce_available_locales              = false
    I18n.available_locales, I18n.default_locale = saved
    I18n.enforce_available_locales              = strict
  end

  def request(locale)
    env                = {}
    env['otto.locale'] = locale unless locale.nil?
    described_class.new(app, fallback_locale: fallback_locale).call(env)
    seen
  end

  it 'keeps a locale I18n has' do
    expect(request('fr_CA')).to eq(env: 'fr_CA', i18n: :fr_CA)
  end

  it 'takes the first available locale of the configured fallback chain' do
    expect(request('fr')).to eq(env: 'fr_FR', i18n: :fr_FR)
  end

  it 'takes a regional variant when no chain is configured for the code' do
    expect(request('it')).to eq(env: 'it_IT', i18n: :it_IT)
  end

  it 'uses the default for a code with no available locale, and for none at all', :aggregate_failures do
    expect(request('zz')).to eq(env: 'en', i18n: :en)
    expect(request('')).to eq(env: 'en', i18n: :en)
    expect(request(nil)).to eq(env: 'en', i18n: :en)
  end

  context 'when the chain names locales the install does not have' do
    let(:available) { [:en, :fr_CA] }

    it 'skips them' do
      expect(request('fr')).to eq(env: 'fr_CA', i18n: :fr_CA)
    end
  end

  context 'when only the end of the chain is available' do
    let(:fallback_locale) { { 'it' => %w[it_CH en] } }

    it 'prefers a regional variant of the language to another language' do
      expect(request('it')).to eq(env: 'it_IT', i18n: :it_IT)
    end
  end

  context 'without a fallback map' do
    let(:fallback_locale) { nil }

    it 'still finds the regional variant' do
      expect(request('fr')).to eq(env: 'fr_CA', i18n: :fr_CA)
    end
  end

  it 'resolves every code that locale detection accepts' do
    allow(OT).to receive(:supported_locales).and_return(available.map(&:to_s))

    Onetime::Application::MiddlewareStack.build_available_locales.each_key do |code|
      expect(I18n.available_locales).to include(request(code)[:env].to_sym), "#{code} was not resolved"
    end
  end
end

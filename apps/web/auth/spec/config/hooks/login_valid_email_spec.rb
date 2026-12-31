# apps/web/auth/spec/config/hooks/login_valid_email_spec.rb
#
# frozen_string_literal: true

# The login_valid_email? check of full authentication mode, run as Rodauth
# runs it: the configured block becomes a method that can call super.

require 'spec_helper'
require 'rodauth'
require_relative '../../../lib/logging'

module Auth; end
Auth.const_set(:Config, Class.new(Rodauth::Auth)) unless defined?(Auth::Config)
Auth::Config.const_set(:Hooks, Module.new) unless Auth::Config.const_defined?(:Hooks, false)

require_relative '../../../config/hooks/account'

RSpec.describe 'Auth::Config::Hooks::Account login_valid_email?' do
  let(:rodauth) do
    # Takes every other setting and hook that the module configures.
    recorder = Class.new do
      attr_reader :check

      def login_valid_email?(&block) = @check = block
      def method_missing(*) = nil
      def respond_to_missing?(*) = true
    end.new
    Auth::Config::Hooks::Account.configure(recorder)

    parent = Class.new { def login_valid_email?(_email) = true }
    Class.new(parent) { define_method(:login_valid_email?, &recorder.check) }.new
  end

  before { allow(Auth::Logging).to receive(:log_auth_event) }

  it 'accepts an ordinary address' do
    expect(rodauth.login_valid_email?('user@example.com')).to be(true)
  end

  ['a,b@example.com', 'a=?utf-8?q?=40example.org=2cx?=@example.com'].each do |address|
    it "refuses #{address}" do
      expect(rodauth.login_valid_email?(address)).to be(false)
    end
  end
end

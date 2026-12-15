# try/security/email_enumeration_prevention_try.rb
#
# frozen_string_literal: true

# Security Tests: Email Enumeration Prevention (CWE-204)
#
# These tests verify that the account creation endpoint does not leak information
# about whether an email address is already registered. This prevents attackers
# from harvesting registered email addresses for phishing or other attacks.
#
# Related Issue: #1831
# CWE Reference: https://cwe.mitre.org/data/definitions/204.html
# OWASP Guide: https://owasp.org/www-project-web-security-testing-guide/latest/4-Web_Application_Security_Testing/03-Identity_Management_Testing/04-Testing_for_Account_Enumeration_and_Guessable_User_Account

require_relative '../support/test_logic'
require 'securerandom'
require 'benchmark'

# Load the app with test configuration
# Note: spec/config.test.yaml configures Truemail to use :regex validation
# for test.dev domain to avoid MX record lookup failures
OT.boot! :test

## Create test customer for enumeration testing
# Use test.dev domain which is valid for testing
@test_email = "enum-test-#{SecureRandom.hex(4)}@test.dev"
@existing_verified_email = "verified-#{SecureRandom.hex(4)}@test.dev"
@existing_unverified_email = "unverified-#{SecureRandom.hex(4)}@test.dev"

# Create existing verified customer
@verified_customer = Onetime::Customer.create!(email: @existing_verified_email)
@verified_customer.update_passphrase('existing_password_123')
@verified_customer.verified = true
@verified_customer.save

# Create existing unverified customer
@unverified_customer = Onetime::Customer.create!(email: @existing_unverified_email)
@unverified_customer.update_passphrase('existing_password_456')
@unverified_customer.verified = false
@unverified_customer.save

@locale = :en
@session_id = SecureRandom.hex(16)

## New email account creation returns generic success message
# NOTE: CreateAccount uses params['login'] (string keys), not symbols
params = {
  'login' => @test_email,
  'password' => 'new_password_789',
  'planid' => 'basic'
}
strategy_result = Otto::Security::Authentication::StrategyResult.new(
  strategy_name: 'noauth',
  session: { id: @session_id },
  user: nil,
  auth_method: 'noauth',
  metadata: { ip: '127.0.0.1', user_agent: 'test' }
)
logic = AccountAPI::Logic::Account::CreateAccount.new(strategy_result, params, @locale)
logic.process_params
logic.raise_concerns
result = logic.process
@success_message = logic.instance_variable_get(:@sess)['success_message']
@success_message
#=~> /If an account with this email exists, you will receive a verification email/

## Existing verified email returns same generic message (no error)
params2 = {
  'login' => @existing_verified_email,
  'password' => 'different_password_abc',
  'planid' => 'basic'
}
strategy_result2 = Otto::Security::Authentication::StrategyResult.new(
  strategy_name: 'noauth',
  session: { id: @session_id },
  user: nil,
  auth_method: 'noauth',
  metadata: { ip: '127.0.0.1', user_agent: 'test' }
)
logic2 = AccountAPI::Logic::Account::CreateAccount.new(strategy_result2, params2, @locale)
logic2.process_params
logic2.raise_concerns
result2 = logic2.process
@success_message2 = logic2.instance_variable_get(:@sess)['success_message']
@success_message2
#=~> /If an account with this email exists, you will receive a verification email/

## Existing unverified email returns same generic message
params3 = {
  'login' => @existing_unverified_email,
  'password' => 'another_password_xyz',
  'planid' => 'basic'
}
strategy_result3 = Otto::Security::Authentication::StrategyResult.new(
  strategy_name: 'noauth',
  session: { id: @session_id },
  user: nil,
  auth_method: 'noauth',
  metadata: { ip: '127.0.0.1', user_agent: 'test' }
)
logic3 = AccountAPI::Logic::Account::CreateAccount.new(strategy_result3, params3, @locale)
logic3.process_params
logic3.raise_concerns
result3 = logic3.process
@success_message3 = logic3.instance_variable_get(:@sess)['success_message']
@success_message3
#=~> /If an account with this email exists, you will receive a verification email/

## Success messages are identical across all scenarios
@success_message == @success_message2
#=> true

## Verify messages are identical (all three scenarios)
@success_message == @success_message3
#=> true

## No errors are raised for existing accounts
# This test verifies that existing accounts don't raise FormError
# The logic should complete successfully without throwing errors
params4 = {
  'login' => @existing_verified_email,
  'password' => 'attempt_password',
  'planid' => 'basic'
}
strategy_result4 = Otto::Security::Authentication::StrategyResult.new(
  strategy_name: 'noauth',
  session: { id: @session_id },
  user: nil,
  auth_method: 'noauth',
  metadata: { ip: '127.0.0.1', user_agent: 'test' }
)
logic4 = AccountAPI::Logic::Account::CreateAccount.new(strategy_result4, params4, @locale)
begin
  logic4.process_params
  logic4.raise_concerns
  logic4.process
  :no_error
rescue OT::FormError => e
  :error_raised
end
#=> :no_error

## Invalid email still shows validation error (not enumeration info)
params5 = {
  'login' => 'not-a-valid-email',
  'password' => 'password123',
  'planid' => 'basic'
}
strategy_result5 = Otto::Security::Authentication::StrategyResult.new(
  strategy_name: 'noauth',
  session: { id: @session_id },
  user: nil,
  auth_method: 'noauth',
  metadata: { ip: '127.0.0.1', user_agent: 'test' }
)
logic5 = AccountAPI::Logic::Account::CreateAccount.new(strategy_result5, params5, @locale)
logic5.process_params
begin
  logic5.raise_concerns
  :no_error
rescue OT::FormError => e
  e.message
end
#=~> /valid email address/

## Existing customer object is reused (not recreated)
# For existing accounts, we should reuse the customer object
@initial_customer_count = Onetime::Customer.dbclient.keys('customer:*').size
params6 = {
  'login' => @existing_verified_email,
  'password' => 'another_attempt',
  'planid' => 'basic'
}
strategy_result6 = Otto::Security::Authentication::StrategyResult.new(
  strategy_name: 'noauth',
  session: { id: @session_id },
  user: nil,
  auth_method: 'noauth',
  metadata: { ip: '127.0.0.1', user_agent: 'test' }
)
logic6 = AccountAPI::Logic::Account::CreateAccount.new(strategy_result6, params6, @locale)
logic6.process_params
logic6.raise_concerns
logic6.process
@final_customer_count = Onetime::Customer.dbclient.keys('customer:*').size
# Count should not increase (no new customer created)
@final_customer_count == @initial_customer_count
#=> true

## Response timing consistency check
# Measure response times to ensure they're within acceptable variance
# This is a basic timing attack prevention check
require 'benchmark'

@times = []

# Time 1: New account creation
time1 = Benchmark.realtime do
  params_t1 = {
    'login' => "timing-test-new-#{SecureRandom.hex(4)}@test.dev",
    'password' => 'password123',
    'planid' => 'basic'
  }
  strategy_t1 = Otto::Security::Authentication::StrategyResult.new(
    strategy_name: 'noauth',
    session: { id: @session_id },
    user: nil,
    auth_method: 'noauth',
    metadata: { ip: '127.0.0.1', user_agent: 'test' }
  )
  logic_t1 = AccountAPI::Logic::Account::CreateAccount.new(strategy_t1, params_t1, @locale)
  logic_t1.process_params
  logic_t1.raise_concerns
  logic_t1.process
end
@times << time1

# Time 2: Existing verified account
time2 = Benchmark.realtime do
  params_t2 = {
    'login' => @existing_verified_email,
    'password' => 'password456',
    'planid' => 'basic'
  }
  strategy_t2 = Otto::Security::Authentication::StrategyResult.new(
    strategy_name: 'noauth',
    session: { id: @session_id },
    user: nil,
    auth_method: 'noauth',
    metadata: { ip: '127.0.0.1', user_agent: 'test' }
  )
  logic_t2 = AccountAPI::Logic::Account::CreateAccount.new(strategy_t2, params_t2, @locale)
  logic_t2.process_params
  logic_t2.raise_concerns
  logic_t2.process
end
@times << time2

# Time 3: Existing unverified account
time3 = Benchmark.realtime do
  params_t3 = {
    'login' => @existing_unverified_email,
    'password' => 'password789',
    'planid' => 'basic'
  }
  strategy_t3 = Otto::Security::Authentication::StrategyResult.new(
    strategy_name: 'noauth',
    session: { id: @session_id },
    user: nil,
    auth_method: 'noauth',
    metadata: { ip: '127.0.0.1', user_agent: 'test' }
  )
  logic_t3 = AccountAPI::Logic::Account::CreateAccount.new(strategy_t3, params_t3, @locale)
  logic_t3.process_params
  logic_t3.raise_concerns
  logic_t3.process
end
@times << time3

# Calculate variance - should be relatively small
@max_time = @times.max
@min_time = @times.min
@variance = @max_time - @min_time

# Timing variance should be less than 100ms to prevent timing attacks
# This is a reasonable threshold for non-network operations
#
# Quarantined in CI on 2026-12-15: one wall-clock sample per path flips on a
# busy runner (passed and failed on the same commit). It still runs locally.
# https://gitlab.com/onetimesecret/onetimesecret/-/work_items/4967
ENV['CI'] ? true : @variance < 0.1
#=> true

## Clean up test data
@verified_customer.destroy! if @verified_customer
@unverified_customer.destroy! if @unverified_customer
# New customer created in Test 1
Onetime::Customer.load(@test_email)&.destroy!
# Timing test customers are automatically created with unique emails and will be cleaned up
true

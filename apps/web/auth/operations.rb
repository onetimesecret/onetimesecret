# apps/web/auth/operations.rb
#
# frozen_string_literal: true

require_relative 'operations/sync_session'
require_relative 'operations/update_password_metadata'
require_relative 'operations/ensure_customer_for_account'
require_relative 'operations/undo_customer_creation'
require_relative 'operations/ensure_default_workspace'
require_relative 'operations/join_domain_organization'
require_relative 'operations/remove_authentication_data'
require_relative 'operations/destroy_customer_record'
require_relative 'operations/set_customer_verification'
require_relative 'operations/disable_mfa'
require_relative 'operations/discard_unproven_api_key'
require_relative 'operations/discard_unproven_password'
require_relative 'operations/discard_unproven_credentials'
require_relative 'operations/remove_unproven_access'
require_relative 'operations/detect_mfa_requirement'
require_relative 'operations/mfa_state_checker'
require_relative 'operations/bind_sso_identity'
require_relative 'operations/confirm_sso_link'
require_relative 'operations/deferred_sso_bind'
require_relative 'operations/prepare_mfa_session'
require_relative 'operations/migrate_password_from_redis'
require_relative 'operations/resolve_login_location'
require_relative 'operations/authorize_tenant_connect'

# Customer admin verbs (colonel API + CLI single implementation, epic #20)
require_relative 'operations/customers'

# apps/api/colonel/logic/colonel.rb
#
# frozen_string_literal: true

require_relative 'base'

module ColonelAPI
  module Logic
    module Colonel
    end
  end
end

# Step-up (sudo) window for tier-1 verbs (#4327). The shared mixin is already
# loaded by base.rb (DestructiveAction#require_elevation! is written against
# it); listed here so the manifest names every colonel-namespaced file.
require_relative 'colonel/elevation'
require_relative 'colonel/get_elevation_status'
require_relative 'colonel/elevate_session'
require_relative 'colonel/drop_elevation'
# Password recovery for a lapsed admin session window (#4331).
require_relative 'colonel/reauthenticate_session'

# System info and stats
require_relative 'colonel/get_colonel_info'
require_relative 'colonel/get_colonel_stats'
require_relative 'colonel/get_system_settings'

# Entitlement preview mode
require_relative 'colonel/get_available_plans'
require_relative 'colonel/set_entitlement_preview'

# Secret management
require_relative 'colonel/list_secrets'
require_relative 'colonel/get_secret_receipt'
require_relative 'colonel/delete_secret'

# Shared identifier handling (email-tolerant account lookup)
require_relative 'colonel/account_identifier'

# Shared identity of the acting colonel's OWN session (self-target interlocks)
require_relative 'colonel/current_session'

# User management
require_relative 'colonel/list_users'
require_relative 'colonel/get_user_details'
require_relative 'colonel/get_account_diagnostics'
require_relative 'colonel/update_user_plan'
require_relative 'colonel/create_checkout_link'
require_relative 'colonel/create_organization_checkout_link'
require_relative 'colonel/set_user_role'
require_relative 'colonel/set_user_verification'
require_relative 'colonel/set_user_suspension'
require_relative 'colonel/change_user_email'
require_relative 'colonel/impersonate_user'
require_relative 'colonel/purge_user'
require_relative 'colonel/set_user_default_organization'

# System monitoring
require_relative 'colonel/get_proxy_headers_debug'
require_relative 'colonel/get_database_metrics'
require_relative 'colonel/get_backup_status'
require_relative 'colonel/get_brand_diagnostics'
require_relative 'colonel/get_redis_metrics'

# Custom domains
require_relative 'colonel/list_custom_domains'
require_relative 'colonel/verify_custom_domain'
require_relative 'colonel/create_custom_domain'
require_relative 'colonel/get_custom_domain'
require_relative 'colonel/remove_custom_domain'
require_relative 'colonel/override_domain_verification'
# Per-domain validation strategy (ADR-015): set/clear, dry-run first
require_relative 'colonel/set_domain_validation_strategy'

# Organizations
require_relative 'colonel/list_organizations'
require_relative 'colonel/get_organization_detail'
require_relative 'colonel/investigate_organization'
require_relative 'colonel/reconcile_organization'
require_relative 'colonel/update_organization_plan'
require_relative 'colonel/transfer_organization_ownership'
require_relative 'colonel/delete_organization'
require_relative 'colonel/manage_entitlement_override'

# Memberships (#3731: add/remove/set-role — op-backed;
# #3907: per-membership entitlement overrides)
require_relative 'colonel/add_membership'
require_relative 'colonel/set_membership_role'
require_relative 'colonel/remove_membership'
require_relative 'colonel/manage_membership_entitlement_override'

# Usage export
require_relative 'colonel/export_usage'

# Queue metrics (RabbitMQ)
require_relative 'colonel/get_queue_metrics'

# Sessions (ticket #40)
require_relative 'colonel/list_sessions'
require_relative 'colonel/get_session_detail'
require_relative 'colonel/delete_session'

# Per-customer sessions view — sidecar-backed (spec 40-sessions-metadata-sidecar)
require_relative 'colonel/list_customer_sessions'
require_relative 'colonel/revoke_customer_session'
require_relative 'colonel/revoke_all_customer_sessions'

# Broadcast banner (ticket #41)
require_relative 'colonel/get_banner'
require_relative 'colonel/set_banner'
require_relative 'colonel/clear_banner'

# Queue DLQ console (ticket #42)
require_relative 'colonel/list_dlqs'
require_relative 'colonel/get_dlq_messages'
require_relative 'colonel/replay_dlq'
require_relative 'colonel/purge_dlq'
# #4343 per-message DLQ verbs (shared target handling first)
require_relative 'colonel/dlq_message_target'
require_relative 'colonel/get_dlq_message'
require_relative 'colonel/replay_dlq_message'
require_relative 'colonel/discard_dlq_message'

# #4343 jobs operability (BEGIN)
# Scheduler catalog and chore triggers. The per-message DLQ classes sit with
# the other DLQ requires above.
require_relative 'colonel/list_jobs'
require_relative 'colonel/list_chores'
require_relative 'colonel/run_chore'
# #4343 (END)

# Domain toolbox (ticket #43)
require_relative 'colonel/list_orphaned_domains'
require_relative 'colonel/probe_domain'
require_relative 'colonel/repair_domain'
require_relative 'colonel/transfer_domain'

# Per-domain config records (signin/signup/homepage/api/incoming/sso/mailer):
# view/upsert/delete + ensure-missing (v0.26.2 outage class)
require_relative 'colonel/get_domain_configs'
require_relative 'colonel/upsert_domain_config'
require_relative 'colonel/delete_domain_config'
require_relative 'colonel/ensure_domain_configs'

# Email + rate-limit tools (ticket #44)
require_relative 'colonel/list_email_templates'
require_relative 'colonel/preview_email_template'
require_relative 'colonel/send_test_email'
require_relative 'colonel/get_email_config'
require_relative 'colonel/list_rate_limiters'
require_relative 'colonel/inspect_rate_limit'
require_relative 'colonel/reset_rate_limit'

# Email deliverability (bounces / complaints / suppression list)
require_relative 'colonel/get_email_deliverability'
require_relative 'colonel/list_email_suppressions'
require_relative 'colonel/add_email_suppression'
require_relative 'colonel/remove_email_suppression'
require_relative 'colonel/list_email_deliverability_events'
require_relative 'colonel/ingest_email_deliverability_events'
require_relative 'colonel/sync_email_deliverability'
require_relative 'colonel/get_email_provider_status'
require_relative 'colonel/lookup_email_recipient'
require_relative 'colonel/list_email_messages'

# Billing catalog (ticket #45), Stripe-linked organization roster, and local
# webhook/federation observability (#4347).
require_relative 'colonel/get_billing_catalog'
require_relative 'colonel/list_stripe_organizations'
require_relative 'colonel/list_stripe_webhook_events'
require_relative 'colonel/get_stripe_webhook_event'
require_relative 'colonel/list_pending_federated_subscriptions'

# Observability: audit trail reader + export + daily activity trends
require_relative 'colonel/list_colonel_audit_events'
require_relative 'colonel/export_colonel_audit_events'
require_relative 'colonel/get_trends'

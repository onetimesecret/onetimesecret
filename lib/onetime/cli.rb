# lib/onetime/cli.rb
#
# frozen_string_literal: true

require 'dry/cli'
require 'onetime'
require 'onetime/models'
require 'onetime/migration'

require 'v2/logic'

require_relative 'cli/option_types'
require_relative 'cli/write_gate'

module Onetime
  module CLI
    extend Dry::CLI::Registry

    # Included by both base classes below. Rejects a token that names no child
    # of a parent command.
    #
    # dry-cli 1.4.1 (CommandRegistry#get): when a node is both a command and a
    # parent, a following token that names no child falls back to that node,
    # with the leftover words in `args:`. A parent whose `call(**)` ignores
    # them prints its usage and exits 0, so a typo or a removed verb looks like
    # success to a script. Every such parent takes `args: []` and calls
    # `reject_unknown_subcommand(args)` first, before it boots anything.
    #
    # Per-command hooks:
    # - REMOVED_SUBCOMMANDS = { 'verb' => 'replacement' } names verbs that were
    #   removed and where they went; the hint replaces the spelling suggestion.
    # - unknown_subcommand_usage(io) prints the usage after the error. The
    #   default lists the registered children.
    module SubcommandGuard
      protected

      def reject_unknown_subcommand(args)
        return if args.nil? || args.empty?

        token = args.first
        warn "Unknown subcommand: #{token}"

        removed = self.class.const_defined?(:REMOVED_SUBCOMMANDS) ? self.class::REMOVED_SUBCOMMANDS : {}
        if removed.key?(token)
          warn "`#{token}` was removed; use: #{removed[token]}"
        else
          suggestion = DidYouMean::SpellChecker.new(dictionary: subcommand_names).correct(token).first
          warn "Did you mean `#{suggestion}`?" if suggestion
        end
        warn ''
        unknown_subcommand_usage($stderr)
        exit 1
      end

      def unknown_subcommand_usage(io)
        io.puts "Subcommands: #{subcommand_names.join(', ')}"
        io.puts 'Add --help for details.'
      end

      # The children registered under this command. CommandRegistry#set hands
      # the node's children to the command class (Node#subcommands!), so the
      # names come from the registry, not a hand-kept list. Hidden children are
      # left out.
      def subcommand_names
        children = self.class.subcommands
        return [] unless children.respond_to?(:each_pair)

        children.each_pair.reject { |_name, node| node.hidden }.map(&:first).sort
      end
    end

    # Base command class that boots the application
    #
    # Dry::CLI 1.4.1 never coerces `type: :integer` / `type: :float`, so a
    # supplied flag would reach `call` as a String while an omitted one keeps
    # the declared numeric default. That is fixed one level up, in dispatch:
    # require_relative 'cli/option_types' above prepends a hook to Dry::CLI
    # itself, so it applies to every command regardless of base class and no
    # command's ancestor chain is touched. See that file for the analysis.
    class Command < Dry::CLI::Command
      include SubcommandGuard

      def boot_application!
        # Make sure all the models are loaded before calling boot
        OT.boot! :cli
      end

      protected

      def require_sudo
        return if Process.uid.zero?
        return if ENV['RACK_ENV'] == 'test'

        raise 'Must run as root or with sudo'
      end

      def verbose?
        ARGV.intersect?(['-v', '--verbose'])
      end

      def debug?
        OT.debug?
      end

      def valid_email?(email)
        return false if email.nil? || email.to_s.empty?

        Onetime::Utils::EmailFormat.single_mailbox?(email) &&
          Truemail.validate(email.to_s).result.valid?
      end
    end

    # Command class that delays boot (for commands that handle boot themselves)
    class DelayBootCommand < Dry::CLI::Command
      include SubcommandGuard

      protected

      def require_sudo
        return if Process.uid.zero?
        return if ENV['RACK_ENV'] == 'test'

        raise 'Must run as root or with sudo'
      end

      def verbose?
        ARGV.intersect?(['-v', '--verbose'])
      end

      def debug?
        OT.debug?
      end
    end
  end
end

# Load core CLI commands
require_relative 'cli/simple_commands'
require_relative 'cli/status_command'
require_relative 'cli/demo_status_command'
require_relative 'cli/server_command'
require_relative 'cli/boot_test_command'
require_relative 'cli/completion_command'
require_relative 'cli/config_group_command'
require_relative 'cli/config_validate_command'
require_relative 'cli/config_brand_command'
require_relative 'cli/migrate_command'
require_relative 'cli/customers/shared'
require_relative 'cli/customers/sync_auth_accounts_command'
require_relative 'cli/customers/dates_command'
require_relative 'cli/customers/purge_inactive_command'
require_relative 'cli/customers/purge_command'
require_relative 'cli/customers/prune_closed_accounts_command'
require_relative 'cli/customers/prune_unverified_accounts_command'
require_relative 'cli/customers/clear_pending_passwords_command'
require_relative 'cli/customers/unproven_passwords_command'
require_relative 'cli/customers/finish_closures_command'
require_relative 'cli/customers/expire_unverified_command'
require_relative 'cli/customers/show_command'
require_relative 'cli/customers/list_command'
require_relative 'cli/customers/create_command'
require_relative 'cli/customers/verify_command'
require_relative 'cli/customers/unverify_command'
require_relative 'cli/customers/suspend_command'
require_relative 'cli/customers/unsuspend_command'
require_relative 'cli/customers/plan_set_command'
require_relative 'cli/customers/doctor_command'
require_relative 'cli/customers/diagnose_command'
require_relative 'cli/customers/change_email_command'
require_relative 'cli/customers/normalize_emails_command'
require_relative 'cli/customers/set_default_org_command'
require_relative 'cli/customers/backfill_logins_command'
require_relative 'cli/customers_command'
require_relative 'cli/memberships/doctor_command'
require_relative 'cli/memberships/shared'
require_relative 'cli/memberships/set_role_command'
require_relative 'cli/memberships/add_command'
require_relative 'cli/memberships/remove_command'
require_relative 'cli/memberships/entitlement_command'
require_relative 'cli/memberships/entitlement_grant_command'
require_relative 'cli/memberships/entitlement_revoke_command'
require_relative 'cli/memberships/entitlement_clear_command'
require_relative 'cli/memberships/entitlement_show_command'
require_relative 'cli/memberships_command'
require_relative 'cli/domains/shared'
require_relative 'cli/domains/doctor_command'
require_relative 'cli/domains/inspect_vhost_command'
require_relative 'cli/domains/create_command'
require_relative 'cli/domains/probe_command'
require_relative 'cli/domains/repair_command'
require_relative 'cli/domains/remove_command'
require_relative 'cli/domains/transfer_command'
require_relative 'cli/domains/strategy_command'
require_relative 'cli/domains/verify_command'
require_relative 'cli/domains/orphaned_command'
require_relative 'cli/domains/shared_senders_command'
require_relative 'cli/domains/list_command'
require_relative 'cli/domains/backfill_ascii_index_command'
require_relative 'cli/domains/resolve_collisions_command'
require_relative 'cli/domains_command'
require_relative 'cli/sso/backfill_issuer_command'
require_relative 'cli/sso/audit_email_domains_command'
require_relative 'cli/sso_command'
require_relative 'cli/org/shared'
require_relative 'cli/org/doctor_command'
require_relative 'cli/org/reconcile_command'
require_relative 'cli/org/create_command'
require_relative 'cli/org/delete_command'
require_relative 'cli/org/transfer_ownership_command'
require_relative 'cli/org/unarchive_command'
require_relative 'cli/org/entitlement_command'
require_relative 'cli/org/entitlement_grant_command'
require_relative 'cli/org/entitlement_revoke_command'
require_relative 'cli/org/entitlement_clear_command'
require_relative 'cli/org/entitlement_show_command'
require_relative 'cli/org/list_command'
require_relative 'cli/org/show_command'
require_relative 'cli/organizations_command'
require_relative 'cli/audit_command'
require_relative 'cli/apitoken_command'
require_relative 'cli/housekeeping_command'
require_relative 'cli/housekeeping/list_command'
require_relative 'cli/housekeeping/run_command'

# Load migration CLI commands
require_relative 'cli/migrations/backfill_email_hash_command'
require_relative 'cli/migrations/rotate_pending_invitations_command'
require_relative 'cli/migrations/backfill_stripe_email_hash_command'
require_relative 'cli/migrations/backfill_subscription_status_command'
require_relative 'cli/migrations/backfill_secret_counts_command'
require_relative 'cli/migrations/backfill_capabilities_command'
require_relative 'cli/migrations/dedupe_instances_command'
require_relative 'cli/migrations/dedupe_relationships_command'
require_relative 'cli/migrations/dedupe_participations_command'
require_relative 'cli/migrations/grant_probono_entitlements_command'
require_relative 'cli/customers/role_command'
require_relative 'cli/customers/role_reconcile_command'
require_relative 'cli/passwords_command'
require_relative 'cli/test_data_command'
require_relative 'cli/session_command'
require_relative 'cli/totp_command'
require_relative 'cli/ratelimit_command'

# Load banner CLI commands
require_relative 'cli/banner/shared'
require_relative 'cli/banner_command'
require_relative 'cli/banner/set_command'
require_relative 'cli/banner/show_command'
require_relative 'cli/banner/clear_command'

# Load worker and scheduler commands (top-level)
require_relative 'cli/worker_command'
require_relative 'cli/scheduler_command'
require_relative 'cli/scheduler/status_command'

# Load email CLI commands
require_relative 'cli/email'
require_relative 'cli/email/send_command'
require_relative 'cli/email/test_command'
require_relative 'cli/email/templates_command'
require_relative 'cli/email/preview_command'
require_relative 'cli/email/config_command'
require_relative 'cli/email/validate_command'
require_relative 'cli/email/sync_feedback_command'

# Load notification CLI commands
require_relative 'cli/notifications/deliveries_command'

# Load diagnostics CLI commands
require_relative 'cli/diagnostics'
require_relative 'cli/diagnostics/sentry/doctor_command'
require_relative 'cli/diagnostics/sentry/send_test_event_command'
require_relative 'cli/diagnostics/sentry/check_dsn_command'

# Load install CLI commands
require_relative 'cli/install_command'

# Billing read-only views shared with the colonel API. The `billing`,
# `billing catalog` and `billing orgs` parents are all registered by the
# billing app (auto-discovered below). Dry::CLI's registry auto-creates
# intermediate nodes on registration (CommandRegistry::Node#put is a `||=`),
# so registration ORDER does not matter — these requires sit here purely for
# readability. What DOES matter: every intermediate node needs a command
# registered against it, because a parent's help enumerates its children via
# `subcommand.command.description` and a node with no command raises
# NoMethodError on nil. Verified against dry-cli 1.4.1.
require_relative 'cli/billing/catalog_drift_command'
require_relative 'cli/billing/orgs_stripe_command'

# Load queue CLI commands
require_relative 'cli/queue/init_command'
require_relative 'cli/queue/status_command'
require_relative 'cli/queue/reset_command'
require_relative 'cli/queue/dlq_command'
require_relative 'cli/queue/ping_command'

# Auto-discover app CLI commands
apps_root = File.join(ENV['ONETIME_HOME'] || Dir.pwd, 'apps')
if Dir.exist?(apps_root)
  cli_patterns = [
    File.join(apps_root, '*', 'cli', '**', '*_command.rb'),
    File.join(apps_root, '*', '*', 'cli', '**', '*_command.rb'),
  ]

  cli_patterns.each do |pattern|
    Dir.glob(pattern).each do |file|
      require file
    end
  end
end

# lib/onetime/cli/customers_command.rb
#
# frozen_string_literal: true

# CLI command for managing customer records. Shows count and usage when
# invoked without a subcommand.
#
# Usage:
#   bin/ots customers                         # Show count and usage
#   bin/ots customers list                    # List all customers
#   bin/ots customers create user@example.com # Create customer with default role
#

module Onetime
  module CLI
    class CustomersCommand < Command
      desc 'Manage customer records'

      def call(args: [], **)
        reject_unknown_subcommand(args)

        boot_application!

        puts format('%d customers', Onetime::Customer.instances.size)
        puts
        puts 'Usage:'
        puts '  bin/ots customers list                           # List all customers'
        puts '  bin/ots customers list --by-email               # List grouped by email domain'
        puts '  bin/ots customers list --suspended              # List suspended accounts'
        puts '  bin/ots customers create EMAIL                   # Create new customer'
        puts '  bin/ots customers create EMAIL --role colonel    # Create admin'
        puts
        puts 'Subcommands:'
        puts '  bin/ots customers role promote EMAIL       # Promote to colonel'
        puts '  bin/ots customers role demote EMAIL        # Demote to customer'
        puts '  bin/ots customers role list                # List all colonels'
        puts '  bin/ots customers show ID                  # Show customer details'
        puts '  bin/ots customers verify ID                # Mark customer as verified'
        puts '  bin/ots customers unverify ID              # Mark customer as unverified'
        puts '  bin/ots customers suspend ID               # Suspend account (trust & safety)'
        puts '  bin/ots customers unsuspend ID             # Reinstate a suspended account'
        puts '  bin/ots customers plan set ID PLANID       # Set plan (validated against catalog)'
        puts '  bin/ots customers set-default-org ID ORG   # Dry run: default organization change'
        puts '  bin/ots customers set-default-org ID ORG --apply  # Set it (must be a member)'
        puts '  bin/ots customers dates                    # Count by creation year'
        puts '  bin/ots customers dates --by-age           # Count by age bucket'
        puts '  bin/ots customers dates --refresh          # Force cache rebuild'
        puts '  bin/ots customers purge ID                 # Purge ONE account (audited)'
        puts '  bin/ots customers purge-inactive --older-than 3y  # Dry-run BULK inactivity purge preview'
        puts '  bin/ots customers purge-inactive --older-than 3y --purge  # Execute bulk purge'
        puts '  bin/ots customers prune-closed-accounts    # Dry-run: closed auth rows left by old closures (#4819)'
        puts '  bin/ots customers prune-closed-accounts --confirm  # Delete them with their audit logs'
        puts '  bin/ots customers expire-unverified        # Dry-run: unverified accounts past their deadline'
        puts '  bin/ots customers expire-unverified --confirm  # Remove them (for cron, without a scheduler)'
        puts '  bin/ots customers prune-unverified-accounts  # Dry-run: unverified auth rows with no customer record'
        puts '  bin/ots customers prune-unverified-accounts --confirm  # Delete them'
        puts '  bin/ots customers unproven-passwords       # Read-only: accounts that may have a password of someone else'
        puts '  bin/ots customers finish-closures          # Dry-run: records left by interrupted closures (#4830)'
        puts '  bin/ots customers finish-closures --confirm  # Purge them'
        puts '  bin/ots customers sync-auth-accounts       # Sync to auth DB'
        puts '  bin/ots customers sync-auth-accounts --link-account ID --run  # Link one reviewed auth account'
        puts '  bin/ots customers normalize-emails         # Dry-run: mixed-case auth emails (#4726)'
        puts '  bin/ots customers normalize-emails --confirm  # Canonicalize them'
        puts '  bin/ots customers backfill-logins          # Dry-run: accounts.login backfill (ADR-051)'
        puts '  bin/ots customers backfill-logins --confirm  # Apply it'
        puts
        puts 'ID = customer email, extid, objid, or Rodauth account id.'
        puts
        puts 'Remote source (pre-migration):'
        puts '  bin/ots customers dates --redis-url redis://host:6379/6'
        puts '  bin/ots customers purge-inactive --older-than 5y --redis-url redis://host:6379/6'
      end
    end

    register 'customers', CustomersCommand, aliases: ['customer']
  end
end

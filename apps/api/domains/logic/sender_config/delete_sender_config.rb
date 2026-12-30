# apps/api/domains/logic/sender_config/delete_sender_config.rb
#
# frozen_string_literal: true

require 'onetime/models/custom_domain/mailer_config'
require 'onetime/operations/delete_sender_domain'
require 'onetime/operations/sender_identity_lease'
require_relative 'base'
require_relative 'change_logger'

module DomainsAPI
  module Logic
    module SenderConfig
      # Delete Domain Sender Configuration
      #
      # @api Removes the mail sender configuration for a custom domain.
      #   Requires the requesting user to be an organization owner
      #   with custom_mail_sender entitlement.
      #   Returns 200 with JSON confirmation on success.
      #
      # After deletion, the domain will revert to the instance-level default
      # mail sender configuration.
      #
      class DeleteSenderConfig < Base
        include ChangeLogger

        attr_reader :deleted_provider

        def process_params
          @domain_id = sanitize_identifier(params['extid'])
        end

        def raise_concerns
          # Require authenticated user
          raise_form_error('Authentication required', field: :user_id, error_type: :authentication_required) if cust.anonymous?

          # Validate domain_id parameter
          raise_form_error('Domain ID required', field: :domain_id, error_type: :missing) if @domain_id.to_s.empty?

          # Load domain and organization, verify ownership and entitlement
          authorize_sender_config!(@domain_id)
          require_operator_step_up!(@organization, 'manage_org')

          # Verify config exists
          return if Onetime::CustomDomain::MailerConfig.exists_for_domain?(@custom_domain.identifier)

          raise_not_found("Sender configuration not found for domain: #{@domain_id}")
        end

        def process
          OT.ld "[DeleteSenderConfig] Deleting sender config for domain #{@domain_id} by user #{cust.extid}"

          # Hold the domain's sender identity lock from the record removal
          # through the provider teardown, and refuse while provisioning
          # holds it. Provisioning reuses an existing identity, so a config
          # saved and provisioned during the teardown would keep DNS records
          # for the identity the teardown then deletes. With the lock, its
          # provisioning fails instead and the config is saved unprovisioned.
          lock       = Onetime::CustomDomain::MailerConfig.sender_identity_lock(@custom_domain.identifier)
          lease      = Onetime::Operations::SenderIdentityLease.new(lock)
          unless lease.acquire
            raise_form_error('Another change to this sender configuration is in progress. Please try again.', field: :domain_id, error_type: :conflict)
          end

          deleted          = nil
          provider_cleanup = :not_attempted
          provider_outcome = nil
          lease_error      = nil
          begin
            lease.protect do
              # Remove first so concurrent updates can create a replacement
              # without this teardown ever deleting that replacement record.
              deleted = guarded_config_write do
                Onetime::CustomDomain::MailerConfig.remove_for_domain!(@custom_domain.identifier)
              end

              if deleted
                @deleted_provider = deleted.provider
                lease.check!
                provider_cleanup  = :unknown
                result            = delete_sender_domain(deleted)
                provider_cleanup  = result.success? ? :completed : :failed
                provider_outcome  = result.outcome
                lease.check!
              end
            end
          rescue Onetime::Operations::SenderIdentityLease::Lost => ex
            lease_error = ex
          ensure
            # Record removal is committed even if ownership loss prevents the
            # provider call. Keep enough safe context to reconcile that identity.
            # provider_cleanup keeps its completed/failed summary;
            # provider_outcome tells a deletion from an absence or a skip, and
            # stays out of the API response.
            if deleted
              log_sender_config_event(
                event: :domain_sender_config_deleted,
                domain: @custom_domain,
                org: @organization,
                actor: cust,
                provider: @deleted_provider,
                details: {
                  config_deleted: true,
                  from_address: deleted.from_address,
                  provider_cleanup: provider_cleanup,
                  provider_outcome: provider_outcome,
                  lease_lost: !lease_error.nil?,
                },
              )
            end
          end

          if lease_error
            details = { config_deleted: !deleted.nil?, provider_cleanup: provider_cleanup, lease_lost: true }
            message = deleted ? "Sender configuration was deleted; provider cleanup: #{provider_cleanup}. #{lease_error.message}" : lease_error.message
            raise_form_error(message, field: :domain_id, error_type: :conflict, details: details)
          end

          success_data
        end

        def success_data
          {
            success: true,
            message: "Sender configuration deleted for domain #{@custom_domain.display_domain}",
          }
        end

        def form_fields
          {
            domain_id: @domain_id,
          }
        end

        private

        def delete_sender_domain(mailer_config)
          Onetime::Operations::DeleteSenderDomain.new(
            mailer_config: mailer_config,
          ).call
        end
      end
    end
  end
end

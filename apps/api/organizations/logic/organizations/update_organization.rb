# apps/api/organizations/logic/organizations/update_organization.rb
#
# frozen_string_literal: true

require 'stripe'

module OrganizationAPI::Logic
  module Organizations
    # Update Organization
    #
    # @api Updates an organization's display name, description, and/or
    #   billing email. When the billing email changes and a Stripe customer
    #   is linked, the email is synced to Stripe. Only the organization
    #   owner can perform this action.
    #
    # When billing_email is updated and the organization has a linked Stripe
    # customer, this also updates the email in Stripe to keep them in sync.
    #
    # ## Stripe Customer Email Sync
    #
    # The billing email on the Stripe Customer is independent of the account
    # email. This allows customers to:
    # - Use a different email for billing (e.g., accounts@company.com)
    # - Update billing email via Customer Portal (Stripe -> OTS sync via webhook)
    # - Update billing email via OTS settings (OTS -> Stripe sync here)
    #
    # ## Important: Two-Way Sync
    #
    # - OTS -> Stripe: This logic class (on settings save)
    # - Stripe -> OTS: CustomerUpdated webhook handler (on portal changes)
    #
    class UpdateOrganization < OrganizationAPI::Logic::Base
      SCHEMAS = { response: 'organization' }.freeze

      attr_reader :organization, :display_name, :description, :billing_email, :extid

      def process_params
        @extid         = sanitize_identifier(params['extid'])
        @display_name  = sanitize_plain_text(params['display_name'])
        @description   = sanitize_plain_text(params['description'])
        # Support both field names for backwards compatibility
        @billing_email = sanitize_email(params['billing_email'] || params['contact_email'])
      end

      def raise_concerns
        # Require authenticated user
        verify_authenticated!

        # Validate extid parameter
        if @extid.to_s.empty?
          raise_form_error(
            error_key: 'api.organizations.errors.extid_required',
            field: :extid,
            error_type: :missing,
          )
        end

        # Load organization
        @organization = load_organization(@extid)

        require_org_wide_capability!(@organization, 'manage_org')

        # Validate display_name if provided — update accepts exactly what
        # create accepts, so the limits come from CreateOrganization's shared
        # constants (#3907)
        if !display_name.empty? && (display_name.length > CreateOrganization::MAX_DISPLAY_NAME)
          raise_form_error(
            error_key: 'api.organizations.errors.display_name_too_long',
            args: { max: CreateOrganization::MAX_DISPLAY_NAME },
            field: :display_name,
            error_type: :invalid,
          )
        end

        # Validate description if provided (sanitize_plain_text guarantees a
        # String, so no nil guard is needed)
        return unless description.length > CreateOrganization::MAX_DESCRIPTION

        raise_form_error(
          error_key: 'api.organizations.errors.description_too_long',
          args: { max: CreateOrganization::MAX_DESCRIPTION },
          field: :description,
          error_type: :invalid,
        )
      end

      def process
        OT.ld "[UpdateOrganization] Updating organization #{@extid} for user #{cust.extid}"

        # Track if billing email changed for Stripe sync
        billing_email_changed = false
        old_billing_email     = @organization.billing_email

        # Update fields
        changed = []

        unless display_name.empty?
          @organization.display_name = display_name
          changed << :display_name
        end

        unless description.empty?
          @organization.description = description
          changed << :description
        end

        unless billing_email.empty?
          # Update both billing_email and contact_email for consistency
          @organization.billing_email  = billing_email
          @organization.contact_email  = billing_email
          billing_email_changed        = (old_billing_email != billing_email)
          changed.push(:billing_email, :contact_email)
        end

        # Only the submitted fields: the organization was loaded before this
        # request was validated, and its plan can have changed since.
        @organization.persist_fields!(*changed)

        # Sync billing email to Stripe if changed and org has Stripe customer
        # Skip if the change originated from a Stripe webhook (prevents sync loops)
        if billing_email_changed && @organization.stripe_customer_id.to_s.length.positive?
          if Billing::WebhookSyncFlag.skip_stripe_sync?(@organization.extid)
            OT.info '[UpdateOrganization] Skipping Stripe sync (webhook-initiated change)',
              {
                org_extid: @organization.extid,
                new_email: billing_email,
              }
          else
            sync_billing_email_to_stripe(@organization, billing_email, old_billing_email)
          end
        end

        OT.info "[UpdateOrganization] Updated organization #{@extid}"

        success_data
      end

      def success_data
        {
          user_id: cust.extid,
          record: serialize_organization(organization),
        }
      end

      def form_fields
        {
          extid: @extid,
          display_name: display_name,
          description: description,
          billing_email: billing_email,
        }
      end

      private

      # Sync billing email to Stripe Customer
      #
      # Updates the email on the Stripe Customer object. This is a best-effort
      # operation - if it fails, the local update is still preserved and logged.
      #
      # @param org [Onetime::Organization] Organization with stripe_customer_id
      # @param new_email [String] New billing email
      # @param old_email [String, nil] Previous billing email for logging
      def sync_billing_email_to_stripe(org, new_email, old_email)
        OT.info '[UpdateOrganization] Syncing billing email to Stripe',
          {
            org_extid: org.extid,
            stripe_customer_id: org.stripe_customer_id,
            old_email: old_email,
            new_email: new_email,
          }

        Stripe::Customer.update(
          org.stripe_customer_id,
          { email: new_email },
        )

        OT.info '[UpdateOrganization] Stripe customer email updated successfully',
          {
            org_extid: org.extid,
            stripe_customer_id: org.stripe_customer_id,
          }
      rescue Stripe::InvalidRequestError => ex
        # Customer doesn't exist in Stripe (maybe deleted) - log but don't fail
        OT.lw '[UpdateOrganization] Stripe customer not found, skipping email sync',
          {
            org_extid: org.extid,
            stripe_customer_id: org.stripe_customer_id,
            error: ex.message,
          }
      rescue Stripe::StripeError => ex
        # Other Stripe errors - log but don't fail the local update
        OT.le '[UpdateOrganization] Failed to sync billing email to Stripe',
          {
            org_extid: org.extid,
            stripe_customer_id: org.stripe_customer_id,
            error: ex.message,
          }
      end
    end
  end
end

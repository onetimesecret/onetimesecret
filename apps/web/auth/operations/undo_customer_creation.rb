# apps/web/auth/operations/undo_customer_creation.rb
#
# frozen_string_literal: true

require 'auth/account_statuses'
require 'auth/operations/customers/purge'

module Auth
  module Operations
    # Removes the Customer record a request created together with an accounts
    # row, once the transaction that wrote the row was rolled back.
    #
    # The rollback undoes the SQL rows only. The record would stay without an
    # accounts row, and the next sign-in with the address would be refused
    # (Auth::Config::Hooks::OmniAuth.refuse_customer_without_account!).
    #
    # Call it from Sequel's after_rollback, so after the transaction is over:
    #
    #   undo = UndoCustomerCreation.new(db: db, email: account[:email]) { operation.created_customer }
    #   db.after_rollback { undo.call }
    #   ...
    #   undo.remember # after the request's last write to the record
    #
    # ## Whose record it is
    #
    # Only the record the block returns is removed, so a record that existed
    # before, or was adopted, is never touched. From the rollback on, another
    # request can take the address, find the record by it and link it, and on
    # PostgreSQL that link is not visible until it is committed. So the removal
    # first takes the address itself, with an accounts row that is never
    # committed:
    #
    # - Another request that has the address already makes the insert wait for
    #   its transaction, and fail when that commits. The record stays.
    # - Otherwise a later request waits for the removal, finds no record and
    #   creates its own.
    #
    # The record also stays when an accounts row names it, or when it is not as
    # #remember left it: another request changed it.
    #
    # ## What goes with it
    #
    # Customers::Purge removes the default workspace, the memberships and the
    # sessions with the record, and refuses a workspace that is in use. When it
    # stops half-way the record carries the closure marker, and the next sign-in
    # or `bin/ots customers finish-closures` finishes the removal.
    #
    # An invitation the request used to join an organization was there before,
    # so it is put back as it was, with its id and its token. Pass it to
    # #keep_invitation before the join, which destroys it. It is not put back
    # when somebody withdrew, declined, replaced or resent it in the meantime,
    # or when it had expired.
    class UndoCustomerCreation
      REASON = 'the sign-in that created the record was rolled back'

      # What a membership takes over from the invitation it was made from
      # (OrganizationMembership#activate!).
      INVITATION_FIELDS = [
        :invited_email, :role, :invited_by, :invited_at, :resend_count, :domain_scope_id
      ].freeze

      class InvitationChanged < StandardError
      end

      # @!attribute status [r]
      #   @return [Symbol] :nothing_created, :removed, :linked (another request
      #     has the record), or :not_removed
      # @!attribute external_id [r]
      #   @return [String, nil]
      # @!attribute details [r]
      #   @return [Hash] for :not_removed, why; for :removed, what became of an
      #     invitation the request had used
      Result = Data.define(:status, :external_id, :details)

      # @param db [Sequel::Database]
      # @param email [String] the address of the accounts row that was rolled back
      # @yieldreturn [Onetime::Customer, nil] the record the request created
      def initialize(db:, email:, &created_customer)
        @db               = db
        @email            = email
        @created_customer = created_customer
        @remembered       = nil
        @invitation       = nil
      end

      # @param invitation [Onetime::OrganizationMembership, nil] the pending
      #   invitation this request is about to use
      def keep_invitation(invitation)
        @invitation = invitation
      end

      # Notes the record as this request leaves it.
      def remember
        customer    = @created_customer.call
        @remembered = stored_state(customer) if customer
      rescue StandardError => ex
        # Without it #call leaves the record in place and says so.
        OT.le "[undo-customer-creation] could not read the new record: #{ex.class}"
      end

      # Never raises: it runs while the error that rolled the transaction back
      # is on its way to the caller.
      # @return [Result]
      def call
        customer = @created_customer.call
        return result(:nothing_created) unless customer

        with_address_taken { undo(customer) }
      rescue Sequel::UniqueConstraintViolation
        # A live accounts row has the address, and it finds the record by it.
        result(:linked, customer)
      rescue StandardError => ex
        result(:not_removed, customer, reason: 'error', error_class: ex.class.name)
      end

      private

      def with_address_taken
        outcome = nil
        @db.transaction(rollback: :always) do
          @db[:accounts].insert(email: @email, status_id: Auth::AccountStatuses::VERIFIED)
          outcome = yield
        end
        outcome
      end

      def undo(customer)
        return result(:linked, customer) if @db[:accounts].where(external_id: customer.extid).any?
        return result(:not_removed, customer, reason: 'record_changed') unless stored_state(customer) == @remembered

        invitation_used = joined_with_invitation?(customer)
        purge           = Auth::Operations::Customers::Purge.new(
          customer: customer,
          self_service: true,
          reason: REASON,
          # The record is new, so it has no session from before they were tracked.
          sweep_untracked_sessions: false,
        ).call

        unless purge.status == :success && !customer.exists?
          return result(
            :not_removed, customer, reason: 'purge_incomplete', stage: purge.stage, blockers: purge.blockers
          )
        end

        Onetime::Customer.cancel_unverified_expiration(customer.objid)
        result(:removed, customer, **put_back_invitation(used: invitation_used))
      end

      # Whether the record is a member by the invitation as #keep_invitation
      # got it. An invitation that was withdrawn, declined or found to be
      # expired before the join leaves a membership without these fields, and
      # one that was resent leaves other values.
      def joined_with_invitation?(customer)
        return false if @invitation.nil?

        membership = Onetime::OrganizationMembership.find_by_org_customer(
          @invitation.organization_objid, customer.objid
        )
        return false if membership.nil?

        INVITATION_FIELDS.all? { |field| membership.public_send(field) == @invitation.public_send(field) }
      end

      # The membership made from it is gone with the record.
      def put_back_invitation(used:)
        return {} if @invitation.nil?

        organization = @invitation.organization
        return { invitation: 'put_back' } if used && organization && restore_invitation(organization)

        { invitation: 'not_put_back', organization_id: organization&.extid }.compact
      rescue StandardError => ex
        OT.le "[undo-customer-creation] could not put an invitation back: #{ex.class}"
        { invitation: 'lost', organization_id: organization&.extid }
      end

      # Writes the invitation, its token and its place among the pending ones in
      # one transaction. Redis discards it when the invitation or the pending
      # ones changed after the check, and Familia checks again.
      # @return [Boolean] false when the invitation was changed or replaced
      def restore_invitation(organization)
        # atomic_write registers the token before it runs the check.
        return false if invitation_changed?(organization)

        pending = organization.pending_invitations
        watched = [@invitation.dbkey, pending.dbkey, @invitation.invitation_revocation_key]
        check   = -> { raise InvitationChanged if invitation_changed?(organization) }
        Onetime.with_pinned_dbclient do
          @invitation.atomic_write(watch_keys: watched, pre_check: check) do
            pending.add(@invitation.objid, @invitation.invited_at.to_f)
          end
        end || raise(Familia::Problem, 'The invitation was not written')
      rescue InvitationChanged, Familia::OptimisticLockError
        Onetime::OrganizationMembership.token_lookup.remove_field(@invitation.token)
        false
      end

      # The join destroyed the stored invitation. It is there again, with
      # another status, when a request that had read it before the join declined
      # it. Revocation leaves only its marker. Never restore an expired
      # invitation, even after the marker has expired too.
      def invitation_changed?(organization)
        @invitation.expired? ||
          @invitation.dbclient.exists?(@invitation.invitation_revocation_key) ||
          @invitation.exists? ||
          !Onetime::OrganizationMembership.find_pending_by_email(organization, @invitation.invited_email).nil?
      end

      # The stored fields, not the ones in memory, with the organizations the
      # record is in and the record its address leads to.
      def stored_state(customer)
        [
          customer.dbclient.hgetall(customer.dbkey),
          customer.participations.to_a.map(&:to_s).sort,
          Onetime::Customer.email_index[customer.email],
        ]
      end

      def result(status, customer = nil, **details)
        Result.new(status: status, external_id: customer&.extid, details: details)
      end
    end
  end
end

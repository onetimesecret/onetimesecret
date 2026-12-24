# apps/web/auth/operations/customers/set_verification.rb
#
# frozen_string_literal: true

# Reuses (does not rewrite) the incumbent verification op. The CLI runs outside
# the auth app's autoloader, so require the dependency explicitly.
require 'onetime/models/colonel_audit_event'
require 'onetime/audited_failure'
require 'onetime/operations/audit_attempt'
require 'onetime/operations/customers/role_support'
require 'auth/operations/set_customer_verification'

module Auth
  module Operations
    module Customers
      # ADMIN verification wrapper: set a customer's verified state as a colonel /
      # operator action, and record it in the admin audit trail.
      #
      # This deliberately does NOT re-implement verification — it delegates to the
      # incumbent Auth::Operations::SetCustomerVerification (the cross-store
      # Redis+SQL writer) and adds exactly one ColonelAuditEvent on a successful
      # change (epic #20 CONTRACT 4 / #21) — and, since #4337, one per
      # no-change attempt too, under the same verb with
      # `outcome: 'no_change'`. When the call applied a deferred federated
      # subscription (#4735), the event carries `federation_claimed: true` on
      # either path, since that grant is a real effect the symbol alone hides.
      # `sign_up_password_removed: true` is there for the same reason, when the
      # verification removed the password of a pending sign-up.
      #
      # ## Why a wrapper instead of auditing inside SetCustomerVerification
      #
      # SetCustomerVerification is also driven by the self-service Rodauth
      # `after_verify_account` hook — a customer verifying their own email is NOT
      # an admin action and must not land in the admin audit trail. Auditing there
      # would mislabel self-service verifications as admin activity. So the audit
      # lives in this admin-only wrapper; the colonel endpoint and the
      # `bin/ots customers verify/unverify` command call the wrapper, while the
      # Rodauth hook keeps calling the bare op.
      #
      # Return value and error classes are passed through unchanged so existing
      # adapters keep their exact control flow:
      #   :success | :no_change  (symbols, same as the underlying op)
      #   raises SetCustomerVerification::{NoAuthDatabase, AccountNotFound, AccountClosed}
      #
      # ## Interlocks (#4328 / review B-1)
      #
      # `has_system_role?` refuses every elevated role to an unverified account
      # ("Defense in depth: System roles require email verification"), so
      # UNVERIFYING a colonel is a demotion by another name — and it used to be
      # reachable in one un-gated POST, straight past any last-colonel check on
      # the role endpoint. Two refusals therefore live here, next to the audit,
      # so `bin/ots customers unverify` is bound by them too:
      #
      #   :self_unverify — the acting colonel unverifying their own account
      #   :last_colonel  — unverifying the only remaining active colonel
      #
      # They join the existing symbol contract rather than introducing a Result
      # struct, because three adapters already `case` on the returned symbol.
      class SetVerification
        include Onetime::AuditedFailure
        include Onetime::Operations::AuditAttempt
        include Onetime::Operations::Customers::RoleSupport

        AUDIT_VERB = 'customer.set_verification'

        # Statuses that MUTATE nothing but each record one `result: :failure`
        # event. Same rationale as {Customers::SetRole::REFUSAL_STATUSES}: an
        # authenticated privileged refusal is traceable; an authorization
        # rejection is not audited at all.
        REFUSAL_STATUSES = [:last_colonel, :self_unverify].freeze

        # This wrapper's whole job is the audit event, and the three documented
        # error classes below are ALL raised by the inner op BEFORE it — so an
        # operator repeatedly trying to verify a closed or missing account left
        # no trace at all, which is precisely the state the trail exists to show.
        # NoAuthDatabase additionally means the cross-store write could not even
        # be attempted. Records one `result: :failure` and re-raises.
        audit_failures :call,
          verb: AUDIT_VERB,
          target: -> { @customer&.extid },
          detail: -> { { verified: @verified } }

        # @param customer [Onetime::Customer] target (caller ensures non-nil,
        #   non-anonymous)
        # @param verified [Boolean] target state
        # @param actor [String, #extid, #email] acting admin's PUBLIC identity
        #   (colonel extid/email, or a CLI sentinel). Never an internal objid.
        # @param verified_by [String, nil] provenance tag passed through to the
        #   underlying op ('cli_provision', 'colonel_admin', …); nil when clearing
        # @param actor_objid [String, nil] the acting colonel's INTERNAL id, for
        #   the self-unverify comparison only (the AUDIT actor stays the public
        #   id above). nil for the CLI and for the self-service callers, which
        #   have no acting colonel.
        # @param enforce_interlocks [Boolean] apply the #4328 unverify refusals.
        #   TRUE for every ADMINISTRATIVE unverify (the colonel endpoint, the
        #   CLI). FALSE only for a CREDENTIAL-PROVENANCE reset — clearing
        #   verification because the address itself changed and is now unproven
        #   (Customers::ChangeEmail). Refusing that would be strictly worse than
        #   the lockout it prevents: it would leave a colonel verified against
        #   an address nobody has proven they control.
        # @param db [Sequel::Database, nil] injectable, passed through
        def initialize(customer:, verified:, actor:, verified_by:, actor_objid: nil,
                       enforce_interlocks: true, db: nil)
          @customer           = customer
          @verified           = verified
          @actor              = actor
          @verified_by        = verified_by
          @actor_objid        = actor_objid
          @enforce_interlocks = enforce_interlocks
          @db                 = db
        end

        # @return [Symbol] :success or :no_change (passthrough from the inner
        #   op), or :self_unverify / :last_colonel when an interlock refused
        # @raise [SetCustomerVerification::NoAuthDatabase, SetCustomerVerification::AccountNotFound,
        #   SetCustomerVerification::AccountClosed]
        def call
          # INTERLOCKS (#4328) run BEFORE the cross-store write, so a refusal
          # mutates nothing. Only the UNVERIFY arm is interlocked; verifying is
          # the restorative direction and can never cause a lockout.
          refusal = unverify_refusal
          return build(refusal) if refusal

          # Was the target an ACTIVE colonel (colonel role + mailbox proof)
          # going in? Read BEFORE the write and ONLY on the interlocked unverify
          # path. Only that unverify can empty the roster, so only it may be
          # rolled back below. A colonel-role account that was NOT active — an
          # unverified record carrying a stale provenance (CLI creation with
          # --no-verified used to stamp 'cli_provision' regardless) — reaches the
          # inner op as a provenance-only clear: it removed no colonel, so an
          # empty roster afterwards is not this op's doing, and "rolling back"
          # would VERIFY it, handing the account the colonel eligibility it never
          # had (#4735 review).
          #
          # The provenance to restore is read here too. On its write path
          # SetCustomerVerification#update_customer! assigns verified_by whatever
          # was passed, and the unverify arm passes nil (SetUserVerification
          # #verified_by_tag returns nil when clearing), so the write blanks it
          # in memory. The rollback must restore
          # this ORIGINAL tag, not the nil this op was called with — otherwise a
          # concurrent double-unverify re-verifies the surviving colonel with
          # verified_by wiped, destroying the 'colonel_admin'/'email' provenance
          # (#4328). Guarded so other callers (verify arm, non-colonel targets,
          # provenance resets) need not expose it.
          rollback_candidate   = !@verified && @enforce_interlocks &&
                                 @customer.role.to_s == 'colonel' && @customer.mailbox_verified?
          original_verified_by = @customer.verified_by if rollback_candidate

          @inner_op = Auth::Operations::SetCustomerVerification.new(
            customer: @customer,
            verified: @verified,
            verified_by: @verified_by,
            db: @db,
            discard_sign_up_password: @verified,
          )
          result    = @inner_op.call

          # POST-WRITE re-validation (#4328), mirroring SetRole. unverify_refusal
          # above is a check-then-act and is NOT atomic: two concurrent unverifies
          # of the two distinct last colonels can each pass the pre-check and both
          # write, leaving the install with zero verified colonels — recoverable
          # only from the CLI. Re-run the roster check AFTER the write; if this
          # unverify emptied it, roll the unverify back (re-verify) and refuse
          # through the SAME build exit, so the :last_colonel failure still audits.
          # Over-preserving on a concurrent double-rollback is the safe direction.
          # Only for a target that was an active colonel going in (see above):
          # the rollback is a VERIFY, and must never grant proof the target lacked.
          if rollback_candidate && result == :success && unverify_left_no_colonel?
            Auth::Operations::SetCustomerVerification.new(
              customer: @customer,
              verified: true,
              verified_by: original_verified_by,
              db: @db,
            ).call
            return build(:last_colonel)
          end

          @missing_sign_in_method = find_missing_sign_in_method if @verified

          # ONE event whether the state changed or not — a :no_change is
          # recorded with `outcome: 'no_change'` (#4337), see the method.
          record_audit_event(result)

          build(result)
        end

        # Did the inner op apply a deferred federated subscription (#4735)? A
        # `:no_change` verification can still do this — it is the operator's
        # retry for a stranded claim — so adapters report the grant from here
        # rather than reading "nothing happened" off the symbol. False before
        # #call and on every refusal.
        #
        # @return [Boolean]
        def federation_claimed?
          @inner_op&.federation_claimed? || false
        end

        # Did this verification remove the password of a pending sign-up
        # (DiscardUnprovenPassword)? Adapters report it: an account that also
        # has a passkey or a linked SSO identity gets no notice below. False
        # before #call, after an unverify and on every refusal.
        #
        # @return [Boolean]
        def sign_up_password_removed?
          @inner_op&.sign_up_password_removed? || false
        end

        # Did this verification leave an account without a way to sign in?
        # Adapters report it, so the operator can pass that on to the owner.
        #
        # @return [Boolean]
        def no_sign_in_method?
          !missing_sign_in_method.nil?
        end

        # What the account would need for a sign-in, when it has nothing the
        # install accepts.
        #
        # In full auth mode a sign-up stores no password until its address is
        # verified through the emailed link, where the owner chooses one (or
        # registers a passkey). A verification by an operator skips that step,
        # and removes a password that release 0.27.0 stored at sign-up, so the
        # account can be open with nothing to sign in with. The notice
        # differs by what the install accepts (AuthConfig#restrict_to):
        #
        #   :any      - no restriction, and no password, passkey or linked SSO
        #               identity. The password reset is the way in.
        #   :password - passwords only, and the account has none, whatever else
        #               it has. The password reset is the way in.
        #   :webauthn - passkeys only, and the account has none. The password
        #               reset is not served there.
        #   :sso      - SSO only, no linked identity, and no provider trusted
        #               for email linking, whose first sign-in would link one.
        #               The password reset is not served there.
        #
        # nil before #call, after an unverify or a refusal, in simple auth
        # mode (the customer record carries the password there), while email
        # sign-in links are a way in, and when the state could not be read.
        #
        # A restriction set on a custom domain is not read: the account is not
        # tied to one host, and its owner can use the install's own pages.
        #
        # @return [Symbol, nil]
        attr_reader :missing_sign_in_method

        private

        # restrict_to is an access control: the routes of every other method
        # answer 404, so only a credential of the accepted kind counts.
        #
        # Best-effort: the verification is already written, and a failed read
        # here must not turn it into an error.
        def find_missing_sign_in_method
          return nil unless Auth::Operations::SetCustomerVerification.full_auth_mode?

          restriction = Onetime.auth_config.restrict_to
          return nil if email_link_accepted?(restriction)

          db         = @db || Auth::Database.connection
          account_id = db && @inner_op.live_account_id(db)
          return nil unless account_id

          case restriction
          when 'password' then :password unless password?(db, account_id)
          when 'webauthn' then :webauthn unless passkey?(db, account_id)
          when 'sso'      then :sso unless sso_identity?(db, account_id) || sso_links_by_email?
          else
            :any unless password?(db, account_id) || passkey?(db, account_id) || sso_identity?(db, account_id)
          end
        rescue StandardError => ex
          OT.le "[Customers::SetVerification] sign-in method check failed: #{ex.class}: #{ex.message}"
          nil
        end

        # An email link needs no credential on the account.
        def email_link_accepted?(restriction)
          return true if restriction == 'email_auth'

          restriction.nil? && Onetime.auth_config.email_auth_enabled?
        end

        # A password counts in either store: the login-time migration
        # (config/overrides/password_migration.rb) accepts the one on the
        # customer record when the accounts row has no hash, which is the
        # state of an account made by `bin/ots customers create`.
        def password?(db, account_id)
          @customer.has_passphrase? || !db[:account_password_hashes].where(id: account_id).empty?
        end

        def passkey?(db, account_id)
          !db[:account_webauthn_keys].where(account_id: account_id).empty?
        end

        def sso_identity?(db, account_id)
          !db[:account_identities].where(account_id: account_id).empty?
        end

        def sso_links_by_email?
          Onetime.auth_config.sso_providers.any? do |provider|
            Onetime.auth_config.trust_email_for_linking?(provider['route_name'])
          end
        end

        # The #4337 envelope's target hook: the customer's PUBLIC extid, the
        # same target the applied event carries. `audit_verb` defaults to
        # AUDIT_VERB and `audit_actor` to @actor.
        def audit_target = @customer.extid

        # @return [Symbol, nil] the refusal status, or nil to proceed
        def unverify_refusal
          return nil if @verified
          return nil unless @enforce_interlocks

          return :self_unverify if !@actor_objid.to_s.empty? && @actor_objid == @customer.objid
          return :last_colonel if last_colonel_by_verification?(@customer)

          nil
        end

        # Did the just-applied UNVERIFY remove the last verified colonel? (#4328
        # post-write re-validation.) Only meaningful for an interlocked unverify
        # of a colonel — the verify arm and provenance resets can never cause a
        # lockout, and unverifying a non-colonel cannot empty the roster, so all
        # three are guarded before the roster read (mirrors the pre-check).
        def unverify_left_no_colonel?
          return false if @verified
          return false unless @enforce_interlocks
          return false unless @customer.role.to_s == 'colonel'

          active_colonels.empty?
        end

        # Single exit point, so the refusal audit cannot be forgotten at an
        # early return (Memberships::Remove#build).
        def build(status)
          record_refusal(status) if REFUSAL_STATUSES.include?(status)

          status
        end

        # Same verb/target/actor as the success event. Best-effort: never break
        # the op.
        def record_refusal(status)
          Onetime::ColonelAuditEvent.record(
            actor: @actor,
            verb: AUDIT_VERB,
            target: @customer.extid,
            result: :failure,
            detail: { reason: status.to_s, verified: @verified },
          )
        rescue StandardError => ex
          OT.le "[Customers::SetVerification] refusal audit failed: #{ex.class}: #{ex.message}"
        end

        # ONE event per call, on the OPERATOR trail, whatever the inner op did.
        #
        # A `:no_change` mutated nothing, but it is still a deliberate admin
        # attempt to verify (or unverify) a named account, so it is recorded
        # under the same verb with `outcome: 'no_change'` (#4337) rather than
        # dropped — the same reasoning as SetRole and SetSuspension. Without it
        # the trail could show nothing while an operator repeatedly poked at an
        # account's verification state.
        #
        # Either event carries `federation_claimed: true` when the call applied
        # a deferred federated subscription (#4735). On the :no_change path
        # that grant is the only thing the call did, and a row reading
        # `outcome: no_change` with nothing else would hide a plan change.
        #
        # `sign_up_password_removed: true` marks a verification that removed
        # the password of a pending sign-up. An unverify does not bring it back.
        #
        # NOT fail-closed on either path: verification is reversible, and the
        # owner of an account whose password it removed can choose another.
        def record_audit_event(result)
          detail                            = { verified: @verified }
          detail[:federation_claimed]       = true if federation_claimed?
          detail[:sign_up_password_removed] = true if sign_up_password_removed?
          return record_no_change_attempt(detail) unless result == :success

          Onetime::ColonelAuditEvent.record(
            actor: audit_actor,
            verb: audit_verb,
            target: audit_target,
            result: :success,
            detail: detail,
          )
        end
      end
    end
  end
end

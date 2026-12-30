# apps/web/auth/operations/customers/set_suspension.rb
#
# frozen_string_literal: true

require 'onetime/models/colonel_audit_event'
require 'onetime/audited_failure'
require 'onetime/audit_reason'
require 'onetime/operations/audit_attempt'
require 'onetime/operations/sessions/store'
require 'auth/database'

module Auth
  module Operations
    module Customers
      # Suspend / unsuspend a customer — the trust & safety "pause button".
      #
      # The ONE implementation of the suspension verb. The colonel
      # `SuspendUser` / `UnsuspendUser` Logic classes are thin adapters over
      # it. This is a MUTATING admin op, so it records exactly one
      # ColonelAuditEvent per successful change (epic #20 CONTRACT 4 / #21).
      # An idempotent no-op (already in the target state) mutates nothing but
      # is STILL audited, under the same verb with `outcome: 'no_change'`
      # (#4337): the operator deliberately attempted a suspension, and that
      # attempt is the fact a reviewer needs — whether the account was already
      # in that state is the outcome, not the question.
      #
      # ## Destroys no data (unlike purge), but not fully reversible
      #
      # Suspension destroys no customer data: it flips `suspended` to 'true'
      # and stamps who/when/why, and unsuspending clears those fields. It does
      # revoke the customer's OAuth provider grants (full mode), which
      # unsuspending does not restore: the relying party asks for consent
      # again. Suspending an already suspended account reruns that revocation
      # and audits it as an applied effect when it revoked or failed. The enforcement lives at
      # the auth layer — login (Core::Logic::Authentication::AuthenticateSession)
      # rejects suspended customers after credential verification, and
      # BaseSessionAuthStrategy refuses their sessions on every request — so
      # the account is dead-on-arrival from the moment the flag is set.
      #
      # ## Session revocation is best-effort hygiene, not the enforcement
      #
      # Suspending also sweeps the session store (the same bounded scan as
      # Onetime::Operations::Sessions::List) and deletes any session whose
      # payload matches the customer's extid or email. Production session
      # payloads are encrypted, so this sweep cannot see inside them — which is
      # fine: the auth-strategy check above rejects those sessions on their
      # next request regardless. The sweep just removes the plainly-readable
      # ones immediately.
      #
      # ## Privilege guard
      #
      # Colonel accounts cannot be suspended ({PrivilegedAccount}) — otherwise
      # one compromised/rogue colonel could lock out every other operator.
      # Demote first (customers role), then suspend.
      class SetSuspension
        include Onetime::LoggerMethods
        include Onetime::AuditedFailure
        include Onetime::AuditReason
        include Onetime::Operations::AuditAttempt

        AUDIT_VERB_SUSPEND   = 'customer.suspend'
        AUDIT_VERB_UNSUSPEND = 'customer.unsuspend'

        # The PrivilegedAccount guard below raises BEFORE the success-path
        # `record` call, so without this the refusal is invisible in the audit
        # trail — a colonel repeatedly trying to suspend another colonel leaves
        # no record. Records one `result: :failure` event and re-raises.
        audit_failures :call,
          verb: -> { @suspended ? AUDIT_VERB_SUSPEND : AUDIT_VERB_UNSUSPEND },
          target: -> { @customer&.extid }

        # Raised when asked to suspend a colonel-role account. Adapters catch
        # this (colonel -> form error). It is also a backstop: adapters should
        # validate up front for good UX.
        class PrivilegedAccount < StandardError; end

        # @!attribute status [r]
        #   @return [Symbol] :success (state changed) or :no_change (already there)
        # oauth_grants_revoked: grants revoked, 'failed', or nil when there
        # are no OAuth grants to check (see #revoke_oauth_grants).
        # oauth_grants_unchecked: nil, or why a full-mode sweep checked no
        # grants. :no_grants_table: the auth database has no oauth_grants
        # table, which migration 013 always creates, so it is not the server's
        # or is unmigrated (oauth_grants_revoked is nil, as in simple mode).
        # :no_auth_account: no auth account matches the customer (its 0
        # checked nothing), which is right for a customer with no account and
        # also what a process on the wrong auth database sees for every
        # customer. Callers say the grants were not checked.
        Result = Data.define(
          :status,
          :customer,
          :suspended,
          :sessions_revoked,
          :oauth_grants_revoked,
          :oauth_grants_unchecked,
        ) do
          def initialize(oauth_grants_revoked: nil, oauth_grants_unchecked: nil, **)
            super
          end
        end

        # @param customer [Onetime::Customer] target (caller ensures non-nil,
        #   non-anonymous)
        # @param suspended [Boolean] target state
        # @param actor [String, #extid, #email] acting admin's PUBLIC identity
        #   (colonel extid/email, or a CLI sentinel). Never an internal objid.
        # @param reason [String, nil] OPTIONAL operator-supplied why. Stored on
        #   the customer (cleared on unsuspend) AND in the audit detail — this
        #   op predates #4338 and is the precedent the other destructive verbs
        #   now follow; sanitization moved to {Onetime::AuditReason}, which owns
        #   the 255-char bound and the optional-now / required-later rollout.
        # @param dbclient [Object, nil] Redis-like client for the session sweep;
        #   defaults to Familia.dbclient.
        def initialize(customer:, suspended:, actor:, reason: nil, dbclient: nil)
          @customer               = customer
          @suspended              = suspended ? true : false
          @actor                  = actor
          @reason                 = normalize_reason(reason)
          @dbclient               = dbclient
          @oauth_grants_unchecked = nil
        end

        # @return [Result]
        # @raise [PrivilegedAccount] when suspending a colonel-role account
        def call
          if @suspended && @customer.role.to_s == 'colonel'
            raise PrivilegedAccount, 'Colonel accounts cannot be suspended. Demote the role first.'
          end

          if @customer.suspended? == @suspended
            # Suspending an already suspended account sweeps its OAuth grants
            # again, which is idempotent: it is the repair for an account
            # suspended before the sweep existed, or whose sweep failed.
            oauth_grants_revoked = revoke_oauth_grants if @suspended
            record_repeat_suspend_event(oauth_grants_revoked)
            return Result.new(
              status: :no_change,
              customer: @customer,
              suspended: @suspended,
              sessions_revoked: 0,
              oauth_grants_revoked: oauth_grants_revoked,
              oauth_grants_unchecked: @oauth_grants_unchecked,
            )
          end

          if @suspended
            @customer.suspended        = true
            @customer.suspended_at     = Familia.now.to_i
            @customer.suspended_by     = actor_label
            @customer.suspended_reason = @reason
          else
            @customer.suspended        = false
            @customer.suspended_at     = nil
            @customer.suspended_by     = nil
            @customer.suspended_reason = nil
          end
          # Only these fields: a full save would put back the password, the API
          # key or the credential watermark this instance loaded, if the owner
          # changed one of them in the meantime.
          @customer.persist_fields!(:suspended, :suspended_at, :suspended_by, :suspended_reason)

          # Best-effort sweep AFTER the flag is saved: any session the sweep
          # cannot see (encrypted payload) is already rejected at the auth
          # layer, so ordering guarantees no window where a swept-but-not-yet
          # -suspended account could re-authenticate.
          sessions_revoked = @suspended ? revoke_sessions : 0

          # OAuth provider grants (opt-in) authenticate at /auth/token and
          # /auth/userinfo with their own tokens and no Rack session, so the
          # session gate's suspension check never sees them, and a refresh
          # token rotates on each use, so they would not lapse. Revoke them on
          # suspend. Unsuspending does not restore them: the relying party
          # asks for consent again.
          oauth_grants_revoked = revoke_oauth_grants if @suspended

          # One audit event per successful mutation, emitted from the op layer.
          #
          # FAIL-CLOSED (#4333): suspension revokes the customer's sessions and
          # locks them out of their account; the customer row keeps only the
          # current flag, so an unrecorded suspend/unsuspend is an access change
          # nobody can attribute. The :no_change path returns before this.
          Onetime::ColonelAuditEvent.record(
            actor: @actor,
            verb: @suspended ? AUDIT_VERB_SUSPEND : AUDIT_VERB_UNSUSPEND,
            target: @customer.extid,
            result: :success,
            detail: audit_detail(sessions_revoked, oauth_grants_revoked),
            fail_closed: true,
          )

          # debug level (not info): the audit event is the durable record (see
          # SetRole for the CLI output-contract rationale).
          auth_logger.debug "[#{@suspended ? AUDIT_VERB_SUSPEND : AUDIT_VERB_UNSUSPEND}] " \
                            "#{@customer.extid} by #{actor_label}"

          Result.new(
            status: :success,
            customer: @customer,
            suspended: @suspended,
            sessions_revoked: sessions_revoked,
            oauth_grants_revoked: oauth_grants_revoked,
            oauth_grants_unchecked: @oauth_grants_unchecked,
          )
        end

        private

        # The #4337 envelope's verb hook. This op has no single AUDIT_VERB: the
        # verb names the DIRECTION (suspend vs unsuspend), so the envelope's
        # verb is direction-dependent rather than one constant. The applied
        # event and the audit_failures declaration pick the same pair by hand.
        def audit_verb = @suspended ? AUDIT_VERB_SUSPEND : AUDIT_VERB_UNSUSPEND

        # The #4337 envelope's target hook: the customer's PUBLIC extid, the
        # same target the applied event carries. `audit_actor` defaults to
        # @actor.
        def audit_target = @customer.extid

        # On SUSPEND the reason key is present unconditionally (including as
        # nil), because it predates #4338 and the existing wire/spec shape
        # depends on it. On UNSUSPEND — a release, whose own why is worth just
        # as much — it follows the #4338 rule instead: present only when the
        # operator gave one.
        def audit_detail(sessions_revoked, oauth_grants_revoked = nil)
          return with_reason(sessions_revoked: sessions_revoked) unless @suspended

          detail                        = { reason: @reason, sessions_revoked: sessions_revoked }
          detail[:oauth_grants_revoked] = oauth_grants_revoked unless oauth_grants_revoked.nil?
          detail
        end

        # A no-change attempt (#4337) — the OPERATOR trail, not the observation
        # trail.
        #
        # Nothing changed, but something was ATTEMPTED: an operator asked to
        # suspend (or release) a specific account. That is a deliberate
        # trust & safety action, and "someone tried to suspend this customer
        # last Tuesday" is exactly the fact a reviewer needs — the outcome
        # being "already there" does not make the attempt uninteresting. It
        # also distinguishes a genuine no-op from a suspension whose audit
        # write failed.
        #
        # Same verb and target as the applied event, with `outcome: 'no_change'`
        # marking it. NOT fail-closed: nothing was destroyed or revoked, so
        # there is no untraceable-destruction case for it to surface, and
        # turning an idempotent no-op into a 500 would be a regression.
        #
        # The operator's `reason` (#4338) rides here too: the attempt has a why
        # even when the account was already in the target state, and the
        # customer row records nothing on this path for a reviewer to fall back
        # on.
        def record_no_change_event
          record_no_change_attempt(with_reason(suspended: @suspended))
        end

        # The audit event for a suspend of an already suspended account.
        #
        # The repeat sweep may revoke grants, which unsuspending does not
        # restore, or fail. Either is an applied effect, recorded fail-closed
        # under the suspend verb with `already_suspended: true`, so a reviewer
        # who filters out no_change rows still sees it. A sweep that revoked
        # nothing (0) or had nothing to sweep (nil) is the plain no-change
        # attempt.
        def record_repeat_suspend_event(oauth_grants_revoked)
          return record_no_change_event if [nil, 0].include?(oauth_grants_revoked)

          Onetime::ColonelAuditEvent.record(
            actor: @actor,
            verb: AUDIT_VERB_SUSPEND,
            target: @customer.extid,
            result: :success,
            detail: {
              reason: @reason,
              already_suspended: true,
              sessions_revoked: 0,
              oauth_grants_revoked: oauth_grants_revoked,
            },
            fail_closed: true,
          )
        end

        # Full mode only: simple mode has no accounts or oauth_grants tables.
        # The customer's accounts are matched as Hooks::Account.resolve_customer
        # matches them the other way: by external_id, or by email for an
        # account with no external_id yet.
        #
        # A failure does not undo the suspension, which is already saved. It
        # is logged at error level and recorded as 'failed' in the audit
        # event and the Result. The grants then stay usable, and a refresh
        # token rotates on each use, so suspending the account again (which
        # reruns this sweep) is the operator's repair.
        #
        # @return [Integer, String, nil] grants revoked, 'failed', or nil in
        #   simple mode. A nil for a database without the oauth_grants table,
        #   or a 0 because no auth account matched, also sets
        #   @oauth_grants_unchecked (see Result).
        def revoke_oauth_grants
          return nil unless Onetime.auth_config.full_enabled?

          db = ::Auth::Database.connection
          unless db&.table_exists?(:oauth_grants)
            auth_logger.warn '[suspend] No oauth_grants table for OAuth grant revocation', customer: @customer.extid
            @oauth_grants_unchecked = :no_grants_table
            return nil
          end

          account_ids = customer_account_ids(db)
          if account_ids.empty?
            auth_logger.warn '[suspend] No auth account for OAuth grant revocation', customer: @customer.extid
            @oauth_grants_unchecked = :no_auth_account
            return 0
          end

          revoked = db[:oauth_grants]
            .where(account_id: account_ids, revoked_at: nil)
            .update(revoked_at: Sequel::CURRENT_TIMESTAMP)
          auth_logger.info '[suspend] Revoked OAuth grants', customer: @customer.extid, revoked: revoked if revoked.positive?
          revoked
        rescue StandardError => ex
          auth_logger.error '[suspend] OAuth grant revocation failed',
            customer: @customer.extid,
            error: ex.class.name,
            message: ex.message
          'failed'
        end

        # A blank extid or email matches nothing: `external_id: nil` would
        # select every account without an external_id.
        def customer_account_ids(db)
          extid      = @customer.extid.to_s
          email      = @customer.email.to_s
          conditions = []
          conditions << Sequel.expr(external_id: extid) unless extid.empty?
          unless email.empty?
            conditions << Sequel.&(Sequel.|({ external_id: nil }, { external_id: '' }), { email: email })
          end
          return [] if conditions.empty?

          db[:accounts].where(Sequel.|(*conditions)).select_map(:id)
        end

        # Delete every readable session belonging to this customer. Bounded by
        # construction: the same capped, string-typed cursor scan the session
        # listing uses (Sessions::Store — CONTRACT 6, never a blocking KEYS).
        # Deliberately does NOT route through Sessions::Delete: that op writes
        # one `session.delete` audit event per session, which would spam the
        # audit trail; here the single suspend event carries the revoked count.
        #
        # @return [Integer] number of session keys deleted
        def revoke_sessions
          store   = Onetime::Operations::Sessions::Store
          db      = @dbclient || Familia.dbclient
          revoked = 0

          store.scan_keys(db).each do |key|
            data = store.load_data(db, key)
            next unless data
            next unless matches_customer?(data)

            db.del(key)
            revoked += 1
          end

          revoked
        end

        # A session belongs to the customer when one of its identity fields
        # EXACTLY equals the customer's extid or email (case-insensitive).
        # Deliberately stricter than the search's substring predicate — a
        # substring match here could revoke a different customer's session
        # (e.g. a@b.com would substring-match aa@b.com's session).
        def matches_customer?(data)
          identities = [
            data['email'],
            data['external_id'],
            data['account_external_id'],
          ].compact.map { |value| value.to_s.downcase }

          [@customer.extid, @customer.email].any? do |needle|
            needle = needle.to_s.downcase
            !needle.empty? && identities.include?(needle)
          end
        end

        # Loggable, non-secret actor label (mirrors the audit actor normalization).
        def actor_label
          return @actor if @actor.is_a?(String)
          return @actor.extid if @actor.respond_to?(:extid) && !@actor.extid.to_s.empty?
          return @actor.email if @actor.respond_to?(:email)

          @actor.to_s
        end
      end
    end
  end
end

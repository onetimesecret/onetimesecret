# lib/onetime/models/customer/features/status.rb
#
# frozen_string_literal: true

require 'openssl'

require_relative '../../field_types'

module Onetime::Customer::Features
  module Status
    # See InstanceMethods#mark_closure_started!. Returns whether this call
    # wrote the marker (1 or 0) and the stored marker, or nil when the record
    # is gone.
    MARK_CLOSURE_STARTED = <<~LUA
      if redis.call('EXISTS', KEYS[1]) == 0 then return false end
      local written = redis.call('HSETNX', KEYS[1], 'closure_started_at', ARGV[1])
      return {written, redis.call('HGET', KEYS[1], 'closure_started_at')}
    LUA

    # A closure runs inside one request and is done in seconds. A marker
    # older than this belongs to a closure that is no longer running, so the
    # tools that act on a marker can do so without racing the request that
    # wrote it (see ClassMethods#closure_state).
    CLOSURE_STALE_AFTER = 15 * 60

    def self.included(base)
      OT.ld "[features] #{base}: #{name}"

      base.extend ClassMethods
      base.include InstanceMethods

      # Pull in the BooleanFieldMacro so `boolean_field :verified` becomes
      # available alongside the standard `field` declarations. This is the
      # Familia-idiomatic equivalent of the upstream `encrypted_field`
      # macro: a custom FieldType handles canonicalization at the type
      # level, so callers cannot bypass it via the setter, the fast
      # writer, or by passing the field through Customer.create!.
      base.extend Onetime::Models::FieldTypes::BooleanFieldMacro

      base.field :role
      base.field :joined
      base.boolean_field :verified
      # Provenance tag for how the account became verified; nil when
      # unverified. See Onetime::Customer::VERIFIED_BY_VALUES for the full
      # list of in-use values and where each is written.
      base.field :verified_by

      # Why an sso_jit customer was left unverified at JIT provisioning; one
      # of Onetime::Customer::VERIFICATION_HOLDS, nil when nothing was
      # withheld (every non-SSO record, SSO records that predate the field,
      # and SSO records that were verified at creation). Set once by the
      # OmniAuth JIT hook via EnsureCustomerForAccount and never rewritten,
      # so the customers doctor can tell a record that drifted (auto-
      # repairable: mirror the Verified accounts row) from one where
      # verification was withheld on purpose (never auto-repaired; an
      # operator verifies by hand once the address is confirmed).
      base.field :verification_hold

      # The address, as a keyed digest, for which the sign-in methods from
      # before its first mailed link were removed from an account with a
      # verification_hold (Auth::Operations::RemoveUnprovenAccess). No proof
      # of the mailbox for any other purpose: see #mailbox_verified?.
      base.field :unproven_access_removed_for

      # Reversible trust & safety pause (NOT a role, NOT destructive).
      # A suspended customer keeps all of their data but cannot authenticate:
      # login rejects them and BaseSessionAuthStrategy refuses their sessions.
      # Managed exclusively via the audited SetSuspension op (colonel API);
      # see Auth::Operations::Customers::SetSuspension.
      base.boolean_field :suspended
      base.field :suspended_at      # Unix timestamp when the suspension was applied
      base.field :suspended_by      # acting admin's PUBLIC id (extid), never an objid
      base.field :suspended_reason  # optional operator-supplied reason

      # Account closure in progress or interrupted (#4819). Written by
      # Auth::Operations::TeardownAccount just before it removes the sign-in
      # identity (a self-service closure: by after_close_account, before its
      # purge starts), and deleted with the record when the closure
      # completes. A record that outlives its closure (the
      # Redis deletion failed, or the cleanup stopped part-way, after the
      # SQL identity was removed) keeps it, and `bin/ots customers
      # sync-auth-accounts` refuses to provision a new auth account for it.
      # Unix timestamp; nil on every record no closure has touched.
      base.field :closure_started_at
    end

    module ClassMethods
      # Refuse an unknown verification_hold before anything is written. nil /
      # blank is the stored form of "nothing withheld" and is accepted.
      #
      # @param value [String, Symbol, nil] candidate hold reason
      # @raise [ArgumentError] when value is present and not one of
      #   Onetime::Customer::VERIFICATION_HOLDS
      # @return [void]
      def assert_known_verification_hold!(value)
        return if value.nil? || value.to_s.empty?
        return if Onetime::Customer::VERIFICATION_HOLDS.include?(value.to_s)

        raise ArgumentError,
          "Unknown verification_hold #{value.inspect}; " \
          "expected one of: #{Onetime::Customer::VERIFICATION_HOLDS.keys.join(', ')}"
      end

      # Refuse an unknown verified_by provenance tag before anything is
      # written. nil / blank is NOT rejected here: it is the stored form of
      # "no provenance" (unverified, or a pre-tag record the doctor's
      # verified_by repair backfills as 'legacy'), and callers that clear
      # verification pass it deliberately.
      #
      # @param value [String, Symbol, nil] candidate verified_by tag
      # @raise [ArgumentError] when value is present and not one of
      #   Onetime::Customer::VERIFIED_BY_VALUES
      # @return [void]
      def assert_known_verified_by!(value)
        return if value.nil? || value.to_s.empty?
        return if Onetime::Customer::VERIFIED_BY_VALUES.include?(value.to_s)

        raise ArgumentError,
          "Unknown verified_by provenance #{value.inspect}; " \
          "expected one of: #{Onetime::Customer::VERIFIED_BY_VALUES.join(', ')}"
      end

      # Where a closure stands: the one rule every reader of the closure
      # marker applies (customers finish-closures, diagnose and doctor, and
      # the sign-up that finishes a leftover closure), so none of them can
      # disagree about a record.
      #
      #   :in_progress  the marker is younger than CLOSURE_STALE_AFTER: the
      #                 closure may still be running, and an uncommitted one
      #                 reads as an open account, so nothing acts on it
      #   :rolled_back  older, and the record's own accounts row is live:
      #                 the closure's transaction rolled back
      #   :interrupted  older, with no live accounts row of its own: the
      #                 closure stopped before the record was deleted
      #
      # @param started_at [Integer, String, nil] Customer#closure_started_at
      # @param open_auth_account [Boolean, nil] whether the accounts row with
      #   the record's external_id has a live status (false in simple mode,
      #   which has none); nil when it could not be read
      # @param now [Integer] epoch seconds
      # @return [Symbol, nil] nil when the record is not closing, or when
      #   open_auth_account is nil and the marker is old enough to need it
      def closure_state(started_at, open_auth_account:, now: Familia.now.to_i)
        return if started_at.to_s.empty?
        return :in_progress if now.to_i - started_at.to_i < CLOSURE_STALE_AFTER
        return if open_auth_account.nil?

        open_auth_account ? :rolled_back : :interrupted
      end
    end

    module InstanceMethods
      # Stored form is canonical 'true' / 'false' (see
      # Onetime::Models::FieldTypes::BooleanFieldType), so the predicate is a
      # plain string equality check — no truthy-table, no `to_s.downcase`.
      #
      # True for any verified_by provenance. It says the account is open, not
      # that anyone proved control of the mailbox: see #mailbox_verified?.
      # It reads this Customer record's verified flag, not the Rodauth
      # accounts row (accounts.status_id); the two are kept in step but are
      # separate records and can differ.
      def account_verified?
        !anonymous? && verified == 'true'
      end

      # Deprecated: use #account_verified?. Kept so existing callers keep
      # working. An alias is a copy: a stub on verified? does not reach code
      # that calls account_verified?, so stub the new name. The static guard
      # in spec/unit/onetime/models/customer_verified_predicate_guard_spec.rb
      # flags new calls on customer-named receivers in lib/ and apps/.
      alias verified? account_verified?

      # The verified flag as the datastore holds it now, read without
      # changing this object's fields (a #refresh! would replace every
      # unsaved assignment on it). Decoded and canonicalized the way a load
      # reads the field: Familia JSON-encodes the stored 'true' as
      # "\"true\"", so the raw bytes never equal 'true', and a legacy bare
      # value still counts. Never true for the anonymous customer, as with
      # #account_verified?; that guard reads this object's in-memory `role`, not the
      # stored one.
      #
      # @return [Boolean]
      def stored_verified?
        return false if anonymous?

        stored_flag_verified?(hget('verified'))
      end

      # Does this value, as read from the verified field of a stored record,
      # say verified? For a caller that needs the raw value as well, to
      # compare it in a conditional write.
      #
      # @param raw [String, nil]
      # @return [Boolean]
      def stored_flag_verified?(raw)
        stored = deserialize_value(raw, field_name: :verified)
        Onetime::Models::FieldTypes::BooleanFieldType.truthy?(stored)
      end

      # Was the account verified by following an emailed verification link
      # (verified_by 'email')? Narrower than #mailbox_verified?, which also
      # accepts the other mailbox-proof provenances.
      def verified_by_email_link?
        account_verified? && verified_by.to_s == 'email'
      end

      # Deprecated: use #verified_by_email_link?.
      alias email_verified? verified_by_email_link?

      # Does the record carry proof that this person controls the mailbox?
      # True only for the provenances in Onetime::Customer::MAILBOX_VERIFIED_BY.
      # An IdP-asserted ('sso'), payment, autoverify or legacy stamp satisfies
      # account_verified? but not this (#4735). Fail-closed on a blank provenance.
      def mailbox_verified?
        account_verified? && Onetime::Customer::MAILBOX_VERIFIED_BY.include?(verified_by.to_s)
      end

      # May this customer receive owner notification mail (the reveal notice,
      # Secret#notify_owner_of_reveal, and the expiration warning,
      # Onetime::Jobs::Scheduled::ExpirationWarningJob)? True for a
      # non-anonymous customer with an email that is not blank whose
      # account is verified by any provenance.
      #
      # The gate is account_verified?, the account-level flag, not the
      # stricter mailbox_verified?, so every provenance that sets the flag
      # qualifies (sso, autoverify, stripe_payment, legacy and the mailbox
      # proofs). That rule came from the reveal and expiration gates as
      # !5006 left them. For IdP-asserted addresses it is the project
      # owner's decision of 2026-11-26: such an address is sufficient for
      # delivering owner notifications (ADR-051 decision 6). Keeping every
      # verified provenance notifiable was confirmed by the project owner
      # on 2026-11-27 (a decision in the project thread, not on GitLab).
      # mailbox_verified? stays reserved for gates where holding the
      # mailbox grants authority.
      #
      # An SSO account provisioned at sign-in (JIT) while its IdP reported
      # the address (or its domain owner) as unverified, or whose
      # email_verified claim could not be read, carries a
      # verification_hold (one of Onetime::Customer::VERIFICATION_HOLDS).
      # The OmniAuth JIT hook (apps/web/auth/config/hooks/omniauth.rb,
      # where sso_verified is derived from the account status and the hold)
      # leaves such an account unverified, so it is not notifiable until it
      # is verified (for example by an operator; see #verification_held?).
      # The hold lives only on the Customer record: a record rebuilt by
      # login recovery has lost it and can come back verified 'sso'
      # (apps/web/auth/operations/sync_session.rb).
      #
      # Per-notice preferences (notify_on_reveal?) and secret-side guards
      # (an 'anon' owner_id) stay with the callers. A false answer never
      # raises: the reveal notice skips silently, and the expiration job
      # also takes the receipt off its timeline.
      #
      # @return [Boolean]
      def notifiable?
        !anonymous? && !email.to_s.strip.empty? && account_verified?
      end

      # Must a federated subscription wait for this customer's mailbox proof
      # whatever the caller? Never once the record carries mailbox proof.
      # Otherwise true for two kinds of record:
      #
      #   - an account the IdP vouched for and nobody else did: JIT-
      #     provisioned (provisioning_origin is never rewritten, so a held
      #     record counts too) or carrying the 'sso' stamp (the doctor's
      #     :sso_customer_unverified repair writes it onto records that
      #     predate provisioning_origin). No verify_account step will ever
      #     prove such an address; an operator verification is the re-claim.
      #   - an unverified account on a deployment whose verify_account step
      #     will still prove it (#4754 review, F1). Before this rule the
      #     deferral of a standard signup lived only in the caller's flag, so
      #     the callers that pass the default (the customers doctor repair,
      #     lazy creation, the billing self-heal) could claim a pending record
      #     for an address nobody had proven. The re-claim runs from
      #     after_verify_account through SetCustomerVerification.
      #
      # Deliberately NOT deferred: an account_verified? record with a non-mailbox
      # provenance ('autoverify', 'stripe_payment', 'legacy', blank). Rodauth
      # never re-verifies a Verified row, so such an account has no self-
      # service way to produce mailbox proof; deferring it would leave a new
      # cross-region plan pending until an operator stamped it, and none of
      # those stamps is reachable by an attacker on a verify-enabled
      # deployment. The verify-disabled deployment keeps its documented
      # residual: the predicate is false for its unverified signups, and
      # EnsureDefaultWorkspace logs each such immediate claim. The residual
      # needs the process's auth mode settled; one that resolved simple mode
      # by default defers instead (#verification_step_pending?).
      #
      # This is the record-based rule that both
      # Auth::Operations::EnsureDefaultWorkspace#claim_deferred? and the
      # federated webhook path
      # (Billing::PendingFederatedSubscription.awaiting_mailbox_proof?) read,
      # so a workspace whose claim was deferred cannot receive the same
      # subscription through a direct sync (#4735).
      def federation_claim_deferred?
        return false if mailbox_verified?
        return true if provisioning_origin.to_s == 'sso_jit' || verified_by.to_s == 'sso'

        !account_verified? && verification_step_pending?
      end

      # Does this deployment have an email-verification step that an
      # unverified account still goes through? Reads
      # Onetime.auth_config.verify_account_loaded? (false outside full auth
      # mode). Fails CLOSED, deferring the claim, in the two states where the
      # answer is not known, since the alternative hands a benefit to an
      # address nobody proved:
      #
      #   - the config cannot be read (the read raises). The federation
      #     webhook calls this under its per-hash lock, so the error must
      #     not raise out of it either.
      #   - the process resolved simple mode by default
      #     (Onetime::AuthConfig#simple_by_default?). The config renders the
      #     mode from AUTHENTICATION_MODE with a simple fallback, so a
      #     process whose environment lacks the variable resolves simple
      #     mode whatever the install runs and reads verify_account_loaded?
      #     as false, raising nothing. Such a process cannot tell a
      #     simple-mode install from a full-mode one whose verification step
      #     will still prove the address, and on the latter it would claim
      #     at once: before this rule a bin/ots shell on the host (customers
      #     doctor --repair, billing webhooks replay) or a worker started
      #     without the variable did exactly that, with no audit line (#4754
      #     review, F1 follow-up). The deferral costs a simple-mode install
      #     that runs without the variable its immediate claim for an
      #     unverified signup; the warning names the remedy, and exporting
      #     the variable with either value settles the mode. The shipped
      #     compose files export it on every service; the image sets no
      #     default, so a container started with a plain docker run without
      #     it is in the same state as a host shell.
      #
      # @return [Boolean]
      def verification_step_pending?
        config = Onetime.auth_config
        if config.simple_by_default?
          auth_logger.warn '[customer] AUTHENTICATION_MODE is not set, so simple auth mode was resolved by default; ' \
                           'deferring the federation claim. Export AUTHENTICATION_MODE=full, or =simple if that is ' \
                           'what this install runs',
            { customer: custid }
          return true
        end

        config.verify_account_loaded?
      rescue StandardError => ex
        # The exception object, not its class name: SemanticLogger formats
        # :exception itself and replaces any non-Exception value with an
        # ArgumentError that hides the cause.
        auth_logger.warn '[customer] Could not read the verify_account config; deferring the federation claim',
          { customer: custid, exception: ex }
        true
      end

      # Does revealing this verification secret prove control of THIS
      # customer's current mailbox? The account-verification and password-
      # reset links are delivered to the customer's address, so yes. The
      # email-change confirmation link is delivered to the PROPOSED address,
      # so no: a customer without mailbox proof must not be able to mint it
      # for their current address by confirming a change to one they do
      # control.
      #
      # The secret identifies itself (Secret#kind): 'email_change' is never
      # proof; Secret::MAILBOX_PROOF_KINDS always is. A secret minted before
      # the kind was recorded is classified by how it was minted: only
      # send_verification_email mints a receipt-backed verification secret
      # (Receipt.spawn_pair), so a receipt marks the account-verification
      # link; a receiptless one is a password-reset or an email-change secret
      # and counts only while it is the link this account recorded as its
      # own (reset_secret). A missing or mismatched pointer is never proof:
      # the pointers can only narrow the answer. An unrecorded legacy
      # email-change secret — a second request overwrote the pointer, or a
      # crash landed between the two writes — stays live until it expires
      # and must not read as proof of the current address.
      #
      # @param secret [Onetime::Secret] a secret flagged verification
      # @return [Boolean]
      def mailbox_proof_secret?(secret)
        kind = secret.kind.to_s
        return false if kind == 'email_change'
        return false if verification_pointer_names?(pending_email_change, secret)
        return true if Onetime::Secret::MAILBOX_PROOF_KINDS.include?(kind)

        # Blank kind: minted before the kind was recorded.
        return true unless secret.receipt_identifier.to_s.empty?

        verification_pointer_names?(reset_secret, secret)
      end

      # Does reset_secret name a live password-recovery token?
      #
      # The pointer is shared: send_verification_email records the welcome
      # link there too, and a duplicate signup or an unverified sign-in can
      # resend verification while the account holder has a recovery link out.
      # Overwriting the pointer then fails that link at redemption (#4735
      # review, F6), so a resend asks here first. An empty or dangling pointer,
      # or one naming an earlier verification link, is free to overwrite. A
      # kind-less secret is classified as mailbox_proof_secret? does: receipt-
      # backed is a verification link, receiptless is a recovery token.
      #
      # @param recorded [String] the pointer value to classify; defaults to a
      #   fresh read. A caller that goes on to write passes the value it read
      #   so the write can be conditioned on it (record_verification_pointer!).
      # @return [Boolean]
      def reset_secret_outstanding?(recorded = reset_secret.value.to_s)
        recorded = recorded.to_s
        return false if recorded.empty?

        current = Onetime::Secret.load(recorded)
        return false if current.nil?

        kind = current.kind.to_s
        return kind != 'account_verification' unless kind.empty?

        current.receipt_identifier.to_s.empty?
      end

      # Record a freshly minted verification link as reset_secret, unless the
      # pointer names a live recovery token.
      #
      # The outstanding check and the write are two round trips, so a recovery
      # request can land between them and its token would be lost to the
      # welcome link (#4735 review, F6 concurrent). The write is a compare-
      # and-set against the value the check classified: if the pointer moved
      # in between, whatever moved it keeps it and the welcome link goes out
      # unrecorded — it is mailbox proof by its kind either way.
      #
      # @param secret [Onetime::Secret] the account-verification secret
      # @return [Boolean] true when the pointer now names the secret
      def record_verification_pointer!(secret)
        recorded = reset_secret.value.to_s
        return false if reset_secret_outstanding?(recorded)

        claim_reset_pointer(secret.identifier, expected: recorded)
      end

      # Check if account was created via Stripe payment (not email verified)
      def payment_verified?
        account_verified? && verified_by.to_s == 'stripe_payment'
      end

      # Was verification deliberately withheld at SSO JIT provisioning?
      # True when verification_hold carries a reason (see
      # Onetime::Customer::VERIFICATION_HOLDS); nil / blank reads as not
      # held. Independent of account_verified?: an operator who verifies a held
      # record by hand leaves the hold in place. Should the account be
      # un-verified later, an SSO sign-in does not verify it again
      # (omniauth_verify_account?, apps/web/auth/config/features/omniauth.rb).
      def verification_held?
        !verification_hold.to_s.empty?
      end

      # @param address [String] the address of the accounts row
      # @return [Boolean] false for an address the account got later
      def unproven_access_removed_for?(address)
        recorded = unproven_access_removed_for.to_s
        !recorded.empty? && Rack::Utils.secure_compare(recorded, unproven_access_digest(address))
      end

      # @param address [String] the address of the accounts row
      def record_unproven_access_removed!(address)
        unproven_access_removed_for!(unproven_access_digest(address))
      end

      # Reversible trust & safety pause. Stored form is canonical
      # 'true' / 'false' (BooleanFieldType), so — like account_verified? — the
      # predicate is a plain string equality check. nil (records that
      # predate the field) reads as not suspended.
      def suspended?
        !anonymous? && suspended == 'true'
      end

      # Has an account closure started for this record? Advisory: no access
      # gate reads it, because a closure that commits deletes the record
      # outright. Provisioning tools do read it, so an interrupted closure
      # is never "repaired" by re-creating the auth account it deleted.
      def closing?
        !closure_started_at.to_s.empty?
      end

      # Customer.closure_state for this record.
      def closure_state(open_auth_account:, now: Familia.now.to_i)
        self.class.closure_state(closure_started_at, open_auth_account: open_auth_account, now: now)
      end

      # Single-field write, not a save: the teardown is on its way out of the
      # record, and a full save would push stale in-memory state over newer
      # writes. Not the fast writer either: its HSET would recreate a record
      # a concurrent closure deleted in between, as a one-field hash re-added
      # to the instances index, with no expiry. The script writes only while
      # the record exists, and only once, so a closure that resumes keeps the
      # time the first one started.
      #
      # @return [Symbol, nil] :written when this call wrote the marker, :kept
      #   when the record was already marked (only the writer of a marker
      #   may clear it), nil when the record no longer exists
      def mark_closure_started!(at: Familia.now.to_i)
        written, stored = dbclient.eval(MARK_CLOSURE_STARTED, keys: [dbkey], argv: [serialize_value(at)])
        return if stored.nil?

        self.closure_started_at = deserialize_value(stored, field_name: :closure_started_at)
        clear_dirty!(:closure_started_at) if respond_to?(:clear_dirty!)
        written == 1 ? :written : :kept
      end

      # For a closure that rolled back: the auth account is open, so the
      # record is live again. HDEL never recreates a deleted record.
      def clear_closure_marker!
        remove_field('closure_started_at')
        self.closure_started_at = nil
        clear_dirty!(:closure_started_at) if respond_to?(:clear_dirty!)
      end

      def active?
        # We modify the role when destroying so if a customer is verified
        # and has a role of 'customer' then they are active. A suspended
        # account is never active: suspension is a reversible trust & safety
        # pause enforced consistently at every access gate (auth strategies,
        # org/workspace behavior), so anything gating on active? honors it too.
        account_verified? && role?('customer') && !suspended?
      end

      def pending?
        # A customer is considered pending if they are not anonymous, not verified,
        # and have a role of 'customer'. If any one of these conditions is changes
        # then the customer is no longer pending.
        !anonymous? && !account_verified? && role?('customer') # we modify the role when destroying
      end

      private

      # Keyed with the record's own id and not with the site secret: a new site
      # secret must not make the next mailed link remove what the owner has set
      # up since.
      def unproven_access_digest(address)
        OpenSSL::HMAC.hexdigest('SHA256', objid.to_s, OT::Utils.normalize_email(address))
      end

      # Does this standalone pointer (reset_secret / pending_email_change)
      # currently name the given secret? Blank pointer: no.
      #
      # @param pointer [Familia::StringKey]
      # @param secret [Onetime::Secret]
      # @return [Boolean]
      def verification_pointer_names?(pointer, secret)
        recorded = pointer.value.to_s
        !recorded.empty? && recorded == secret.identifier.to_s
      end
    end

    Familia::Base.add_feature self, :status
  end
end

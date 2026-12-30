# lib/onetime/models/customer.rb
#
# frozen_string_literal: true

require 'rack/utils'
require 'argon2'
require 'bcrypt'

require_relative 'features'
require_relative '../membership_snapshot'

module Onetime
  # Customer
  #
  # ANONYMOUS USER HANDLING (PR #2733):
  # Anonymous/unauthenticated requests now use `cust = nil` instead of a
  # Customer.anonymous singleton. This simplifies authorization logic:
  #   - Check `cust.nil? || cust.anonymous?` or use `anonymous_user?(cust)` helper
  #   - The `anonymous?` method checks `role == 'anonymous'`
  #   - Historical data compatibility: Receipt/Secret check `owner_id == 'anon'`
  #
  # USAGE:
  # - Authenticated: Customer.create!(custid, email)
  # - Anonymous: nil (no Customer object)
  #
  # STATES:
  # - anonymous?: role == 'anonymous'
  # - account_verified?: authenticated + verified == 'true'
  # - active?: verified + role == 'customer'
  # - pending?: authenticated + !verified + role == 'customer'
  #
  # Opaque Identifier Pattern (OWASP IDOR Prevention):
  # Uses dual-ID system to prevent enumeration attacks in URLs/APIs.
  #
  # Primary Keys & Identifiers:
  #   - objid - Primary key (UUID), internal
  #   - extid - External identifier (e.g., ur%{id}), user-facing
  #
  # Foreign Keys:
  #   - user_id (underscore) - Foreign key field, stores the objid value
  #   - All FK relationships use objid values for indexing
  #
  # API Layer:
  #   - Public URLs/APIs should use extid for user-facing references
  #   - Use find_by_extid(extid) to convert extid → object
  #   - Internally, relationships always use objid
  #
  # Logging:
  #   - Use extid. Don't log internal IDs.
  #
  # Easy way to remember: if you can see a UUID, it's an internal ID. If
  # you can't, it's an external ID.
  #
  class Customer < Familia::Horreum
    include Onetime::LoggerMethods

    SCHEMA = 'models/customer'

    # Provisioning origin values for the provisioning_origin field.
    #
    # Tracks how the customer came into being. This is metadata for lifecycle,
    # audit, and occasional copy purposes — not a user class. Capabilities are
    # always determined by role within an organization, never by this value.
    #
    # - canonical_signup: Self-signup on the canonical/main app domain
    # - domain_signup:    Self-signup on a custom domain (CustomDomain context)
    # - invite:           Accepted an organization invitation
    # - sso_jit:          Just-in-time provisioning via OmniAuth/SSO
    # - login_recovery:   Recreated at login by Auth::Operations::SyncSession
    #                     because a Rodauth account existed with no Customer
    #                     record (the original record was lost or never
    #                     written). Verification provenance on such a record
    #                     is DERIVED from persisted auth state, not observed.
    PROVISIONING_ORIGINS = %w[canonical_signup domain_signup invite sso_jit login_recovery].freeze

    # Seconds an email_index entry with no customer record is left alone
    # before Customer.release_stale_email_index treats it as stale. Creation
    # writes the entry first and the record milliseconds later; this is far
    # longer than that takes.
    STALE_EMAIL_INDEX_GRACE = 60

    # Reasons and operator-facing wording for the verification_hold field: WHY
    # an sso_jit customer was deliberately left unverified at JIT provisioning,
    # even though Rodauth opened its accounts row at Verified. nil on every
    # other record.
    #
    # Written once by Auth::Operations::EnsureCustomerForAccount and never
    # rewritten. The customers doctor reports a held record for manual
    # verification instead of auto-repairing it (see
    # Auth::Operations::Customers::Doctor#check_sso_customer_unverified).
    VERIFICATION_HOLDS = {
      'idp_unverified' => 'the IdP reported the email as unverified at sign-in ' \
                          '(email_verified: false, or no GitLab confirmed_at)',
      'domain_unverified' => "the IdP reported the email's domain owner as unverified at sign-in " \
                             '(Entra xms_edov: false)',
      'claim_unreadable' => "the IdP's email_verified claim could not be read at sign-in",
    }.freeze

    # Every verified_by provenance tag the codebase writes. verified_by is
    # nil/empty when unverified. Enforced by Auth::Operations::SetCustomerVerification
    # and Auth::Operations::EnsureCustomerForAccount (ArgumentError on an
    # unknown tag) and audited by Auth::Operations::Customers::Doctor. Which
    # of these count as mailbox proof is decided by MAILBOX_VERIFIED_BY below.
    #
    #   email          - secret reveal by owner (apps/api/v2/logic/secrets/
    #                    {show,reveal}_secret.rb) and Rodauth verify_account
    #                    (apps/web/auth/config/hooks/account.rb)
    #   stripe_payment - payment-initiated signup (apps/web/billing/logic/welcome.rb)
    #   autoverify     - autoverify-mode account creation
    #                    (apps/api/account/logic/account/create_account.rb)
    #   sso            - OmniAuth JIT provisioning (apps/web/auth/config/hooks/
    #                    omniauth.rb), an SSO sign-in that verifies an
    #                    unverified account (apps/web/auth/config/features/
    #                    omniauth.rb), the doctor's :sso_customer_unverified
    #                    repair, and the login-recovery path for accounts
    #                    with an account_identities row
    #   invite_token   - invite signup auto-verification (apps/web/auth/
    #                    config/hooks/account.rb after_create_account)
    #   cli_provision  - CLI customer/apitoken commands (lib/onetime/cli/)
    #   colonel_admin  - colonel admin verification (apps/api/colonel/logic/
    #                    colonel/set_user_verification.rb)
    #   legacy         - backfilled by the doctor's verified_by repair, and
    #                    the login-recovery path for non-SSO accounts
    #                    (a Verified row there does not show how it got so)
    # Keep this list in sync when adding a new provenance writer.
    VERIFIED_BY_VALUES = %w[
      email stripe_payment autoverify sso
      invite_token cli_provision colonel_admin legacy
    ].freeze

    # verified_by values that record proof of MAILBOX control: someone followed
    # a link delivered to the address, or an operator confirmed it by hand.
    # Every other provenance records a weaker fact about the account:
    #
    #   sso            - the IdP asserted the address. Entra and SAML never
    #                    assert mailbox control (#4735); OIDC email_verified
    #                    only says the IdP believes it, and an explicit false
    #                    withholds the stamp altogether (VERIFICATION_HOLDS).
    #   stripe_payment - a card was charged; the billing address was typed.
    #   autoverify     - the deployment skips verification entirely.
    #   legacy         - verified before provenance was recorded; unknown how.
    #   invite_token   - the invitee followed the emailed invitation link,
    #                    but release 0.27.0 and earlier returned the same
    #                    token to whoever managed the invitation, so anyone
    #                    with manage_members could sign up as the invited
    #                    address without its mailbox. The management API
    #                    now takes the membership id and returns no token,
    #                    but the stamp does not record which tokens the
    #                    inviter could read: those issued before, and
    #                    pending ones until `bin/ots migrations
    #                    rotate-pending-invitations` replaces them. The account
    #                    opens verified; authority that needs mailbox proof
    #                    waits for an emailed link
    #                    (password reset, a verification secret) or an
    #                    operator. Same rule as an IdP-asserted address
    #                    (ADR-051 decision 6); OIDC email_verified already
    #                    excluded it (OIDC_EMAIL_VERIFIED_BY).
    #
    # Consumers that mean "this person controls the mailbox" (system roles,
    # verification-secret display, pending-federation claims, signup resend
    # suppression) call Customer#mailbox_verified?, which reads this list.
    # Consumers that only mean "the account is open" keep calling account_verified?.
    # VERIFIED_BY_VALUES above enumerates every provenance writer; keep the
    # two lists in step when adding one.
    MAILBOX_VERIFIED_BY = %w[email colonel_admin cli_provision].freeze

    require_relative 'customer/features'

    using Familia::Refinements::TimeLiterals

    prefix :customer

    feature :expiration
    feature :relationships
    feature :object_identifier
    # Familia's Customer.extid? validator only understands the '%{id}'
    # reference form (it splits the format on that literal); the sprintf
    # '%<id>s' spelling interpolates identically but leaves extid?
    # unconditionally false.
    feature :external_identifier, format: 'ur%{id}' # use builtin extid_lookup index
    feature :required_fields
    feature :increment_field
    feature :counter_fields
    feature :right_to_be_forgotten
    feature :safe_dump_fields
    feature :with_custom_domains
    feature :status
    feature :unverified_expiration
    feature :role_index
    feature :housekeeping

    feature :deprecated_fields
    feature :passphrase_hashing
    feature :legacy_secrets_fields

    # Migration features - REMOVE after v1→v2 migration complete
    feature :with_migration_fields
    feature :customer_migration_fields

    sorted_set :receipts

    # Per-customer LIVE-secret index. member = secret objid, score = created
    # epoch. The read-side companion to the `secrets_active` counter: the
    # counter answers "how many", this answers "which ones", so the colonel
    # customer-detail view can list a customer's secrets without a
    # full-keyspace `secret:*:object` SCAN (the O(all secrets) walk that made
    # the page time out).
    #
    # Written at the SAME two chokepoints as the counter, so index and counter
    # can only drift together — Customer.increment_secrets_active
    # (Receipt.spawn_pair) adds, Customer.decrement_secrets_active
    # (Secret#destroy!) removes. See customer/features/counter_fields.rb.
    #
    # Bounded by construction: the increment side trims to the newest
    # SECRET_INDEX_LIMIT members, so a heavy owner's index can never grow
    # without limit. TTL expiry still leaves dead members behind (no
    # application code runs), exactly like the counter's up-drift; readers
    # must treat a member as a candidate and drop the ones that no longer
    # load.
    sorted_set :secrets

    # Per-customer session index for the colonel's per-customer session view.
    # member = plain sid (== live blob key name `session:<sid>`), score =
    # last_activity epoch. Makes "this customer's sessions" O(sessions-for-user)
    # instead of a global SCAN+decrypt. Written best-effort by
    # Onetime::Operations::Sessions::TrackMetadata; see SessionMetadata.
    sorted_set :active_sessions

    # Written before purge removes a stale participation. Keep its organization
    # reachable for dependency checks across retries until customer destruction.
    set :purge_pending_organization_checks

    hashkey :feature_flags # Per-customer feature toggles

    # Used to track the current and most recently created password reset secret.
    string :reset_secret, default_expiration: 24.hours

    # Used to track a pending email change verification secret.
    string :pending_email_change, default_expiration: 24.hours

    # Shared by requests checking a password. Cancellation deletes it even
    # when none of them has written a confirmation link yet.
    string :email_change_generation, default_expiration: 5.minutes

    # Tracks delivery status of the pending email change confirmation email.
    # Values: queued, sent, failed. Expires with the pending change.
    string :pending_email_delivery_status, default_expiration: 24.hours

    # Set while the sign-in methods from before the first mailed link are
    # removed, and for a while after: when that ended, for requests that were
    # under way (Auth::Operations::RemoveUnprovenAccess). A key of its own, so
    # that a save of the record cannot put an older value back.
    string :unproven_access_removal, default_expiration: 1.hour

    # Persists plan selection through email verification flow.
    # JSON structure: {"product": "identity_plus_v1", "interval": "yearly",
    #                  "captured_at": "2026-05-14T10:30:00Z", "source_url": "/auth/create-account"}
    # Single-use, but consumed LATE (issue #4306): login/verify hooks only
    # PEEK at it when they surface billing_redirect; it is deleted once the
    # authenticated client actually enters the billing plans flow — see
    # #consume_pending_plan_intent! below. The 24h TTL bounds its lifetime
    # when the handoff never happens.
    string :pending_plan_intent, default_expiration: 24.hours

    # Persists the post-auth return destination through the email verification
    # flow (issue #4305). The verification link is routinely opened in a FRESH
    # browser session, so the `?redirect=` the user started at /signup with
    # cannot ride along in the session — it lives here instead, keyed to the
    # Customer, exactly like pending_plan_intent above.
    #
    # Stores a plain internal path (query string and fragment included), never
    # an absolute URL: it is written only after OT::Utils.safe_internal_path?
    # accepts it, and re-validated on read. Single-use: cleared when surfaced
    # after verification.
    string :pending_auth_redirect, default_expiration: 24.hours

    identifier_field :objid

    # Global email index
    #
    # Unique indexes are autopopulated are the finder methods are
    # available immediatley:
    #
    # e.g. Customer.find_by_email(email)
    unique_index :email, :email_index

    # Organization-scoped indexes
    unique_index :email, :email_index, within: Onetime::Organization

    # Participation - bidirectional membership tracking with reverse indexes
    # Organization: org.members gives O(1) access to all members
    # Through model auto-creates OrganizationMembership with role, status, etc.
    participates_in :Organization, :members, score: :joined, through: Onetime::OrganizationMembership, staged: :pending_invitations

    # Familia reads both legacy raw and JSON-encoded participation keys, but
    # 2.12 removes only the JSON form. Remove both in one command so membership
    # and organization deletion cannot leave a legacy reverse-index reference.
    def untrack_participation_in(collection_key)
      index   = participations
      index.warn_if_dirty!
      removed = index.dbclient.srem(
        index.dbkey,
        *[index.serialize_value(collection_key), collection_key.to_s].uniq,
      )
      index.update_expiration
      removed
    end

    field_group :core_fields do
      field :custid
      field :email
    end

    field :locale
    field :planid

    field :last_password_update
    field :last_login

    # Notification preferences
    field :notify_on_reveal  # Boolean string: 'true' or 'false'

    # Per-customer default organization preference
    # Stores the objid of the customer's preferred default organization.
    # When set, OrganizationLoader prioritizes this org over the org's is_default flag.
    # This allows customer support to set a specific org as default for a customer
    # without affecting the org's global is_default setting.
    field :default_org_id

    # A request's Onetime::MembershipSnapshot keeps the default organization
    # this preference resolved to; persisting a change to the preference
    # drops it. Hooked at the writes, not the setter: Familia hydrates a
    # loaded record through its setters, and the customer is loaded more
    # than once in a request. Prepended after the field so Familia's
    # conflict check does not see the overrides; `super` reaches the
    # generated methods.
    module MembershipSnapshotHooks
      def save(...)
        changed = dirty?(:default_org_id)
        super
      ensure
        Onetime::MembershipSnapshot.forget(self) if changed
      end

      def commit_fields(...)
        changed = dirty?(:default_org_id)
        super
      ensure
        Onetime::MembershipSnapshot.forget(self) if changed
      end

      def save_fields(*names, **)
        super
      ensure
        Onetime::MembershipSnapshot.forget(self) if names.any? { |name| name.to_sym == :default_org_id }
      end

      # The fast writer (UpdateDefaultOrganization uses it).
      def default_org_id!(...)
        super
      ensure
        Onetime::MembershipSnapshot.forget(self)
      end
    end
    prepend MembershipSnapshotHooks

    # CustomDomain identifier at signup time.
    # Captured for re-verification and background job context where
    # request domain context is not available. Set by a password sign-up on
    # the domain and by the domain's SSO alike, so it does not say which of
    # the two created the account: read provisioning_origin with it.
    field :signup_domain_id

    # How this customer was provisioned. One of PROVISIONING_ORIGINS.
    # Metadata only — does not affect capabilities. Used for lifecycle,
    # audit, and occasional UX copy. nil for pre-existing records and
    # for paths that don't set it (CLI, tests, migrations).
    field :provisioning_origin

    # When the sign-up join was done for this account (epoch seconds): the
    # one time an account that signed up on a custom domain is made a member
    # of the domain's organization (Onetime::DomainSigninMembership,
    # ADR-055). Blank until then. A value stops a later sign-in from joining
    # a member the owner removed.
    field :domain_signup_joined_at

    # Persisted, non-sensitive account provisioning failure state. The code is
    # stable for routing/alerting, classification is the bounded workspace
    # collision category, and the timestamp records when support should begin
    # its investigation. No exception message, email, or organization id is
    # stored here.
    field :provisioning_failure_code
    field :provisioning_failure_classification
    field :provisioning_failed_at

    PROVISIONING_FAILURE_FIELDS = [
      :provisioning_failure_code,
      :provisioning_failure_classification,
      :provisioning_failed_at,
    ].freeze

    def provisioning_failed?
      !provisioning_failure_code.to_s.empty?
    end

    def mark_provisioning_failed!(code:, classification:, at: Familia.now.to_f)
      self.provisioning_failure_code           = code.to_s
      self.provisioning_failure_classification = classification.to_s
      self.provisioning_failed_at              = at
      persist_fields!(*PROVISIONING_FAILURE_FIELDS)
    end

    def clear_provisioning_failure!
      return false unless provisioning_failed? || !provisioning_failure_classification.to_s.empty? ||
                          !provisioning_failed_at.to_s.empty?

      self.provisioning_failure_code           = nil
      self.provisioning_failure_classification = nil
      self.provisioning_failed_at              = nil
      persist_fields!(*PROVISIONING_FAILURE_FIELDS)
      true
    end

    def init
      super

      # IMPORTANT: Use self.objid (getter) not @objid (instance variable).
      # The ObjectIdentifier feature tracks which generator was used (uuid_v7,
      # uuid_v4, hex, etc.) in @objid_generator_used for provenance tracking.
      # Accessing @objid directly bypasses the lazy generation mechanism and
      # skips provenance tracking, causing ExternalIdentifier derivation to fail.
      self.custid ||= objid
      self.role   ||= 'customer'

      # When an instance is first created, any field that doesn't have a
      # value set will be nil. We need to ensure that these fields are
      # set to an empty string to match the default values when loading
      # from the db (i.e. all values in core data types are strings).
      self.locale ||= ''

      init_counter_fields
    end

    # Underscore means foreign key. This is a convenience method for semantic
    # clarity when comparing, e.g. customer.user_id == team.user_id. We name
    # it user_id to clearly differentiate it from the deprecated custid which
    # will be removed and Customer model will be renamed User.
    def user_id
      objid
    end

    # Checks if this customer has the anonymous role. Previously also checked
    # custid == 'anon' sentinel, but that detection was removed in favor of
    # explicit nil checks at call sites (cust.nil? || cust.anonymous?).
    def anonymous?
      role.to_s.eql?('anonymous')
    end

    def obscure_email
      return 'anonymous@example.com' if anonymous?

      OT::Utils.obscure_email(email)
    end

    def role?(guess)
      role.to_s.eql?(guess.to_s)
    end

    # Check if user wants notification when their secret is revealed
    # @return [Boolean] true if notifications enabled, false otherwise (default)
    def notify_on_reveal?
      notify_on_reveal.to_s == 'true'
    end

    # Consumes (deletes) the pending plan intent at the authenticated billing
    # handoff (issue #4306).
    #
    # The auth hooks that surface billing_redirect on login/two-factor/verify
    # responses only PEEK at the intent
    # (Auth::Config::Hooks::Billing.extract_pending_plan_intent), so a client
    # that crashes between "login response received" and "landed on the plans
    # page" can retry on its next login. THIS is the single consumption point,
    # called when the authenticated customer actually enters the billing plans
    # flow (Billing::Controllers::BillingController#subscription_status). After
    # it runs, subsequent logins carry no billing_redirect — the intent cannot
    # be replayed.
    #
    # Idempotent: deleting an absent key is a no-op.
    #
    # @return [Boolean] true when a stored intent was deleted
    def consume_pending_plan_intent!
      pending_plan_intent.delete!.to_i.positive?
    end

    # Serialize publishing and redeeming a link with credential changes. A
    # password check can be slow, so sample a generation before it and check
    # again under the lock when publishing. Never use a seconds timestamp
    # here: two password changes can complete in the same second.
    def begin_email_change
      with_email_change_lock do
        generation = email_change_generation.value
        if generation
          email_change_generation.update_expiration
          generation
        else
          self.email_change_generation = SecureRandom.hex(16)
        end
      end
    end

    # Even if the lock expires during secret creation, a cancelled request
    # must never publish its token. Check and write on one connection.
    def publish_email_change(generation, identifier)
      Onetime.with_pinned_dbclient do |client|
        client.watch(email_change_generation.dbkey)
        next false unless generation && email_change_generation.value == generation

        transaction do
          self.pending_email_change          = identifier
          self.pending_email_delivery_status = 'queued'
        end.successful?
      ensure
        client.unwatch
      end
    end

    # Rodauth invokes its hooks *inside* the password transaction. Until it
    # commits, another connection can still authenticate the old password.
    # In simple mode the block writes the password before releasing the lock.
    def cancel_email_change_for_credentials!(db: nil)
      with_email_change_lock(db: db) do
        cancel_pending_email_change!
        yield if block_given?
      end
    end

    def with_email_change_lock(db: nil)
      lock  = Familia::Lock.new("customer:#{objid}:email_change_lock")
      token = lock.acquire(ttl: 60)
      unless token
        raise Onetime::TemporarilyUnavailable.new('Please try again shortly.', reason: :concurrent_write)
      end

      release = proc do
        lock.release(token)
      rescue StandardError => ex
        auth_logger.error '[customer] Email change lock release failed', exception: ex
      end
      if db&.in_transaction?
        db.after_commit(&release)
        db.after_rollback(&release)
        deferred = true
      end
      yield
    ensure
      release&.call unless deferred
    end

    # Cancels an email change that waits for its confirmation. The confirmation
    # needs the mailed link and no sign-in, so the change has to go when
    # whoever asked for it may no longer use the account.
    #
    # Raises when Redis fails. The secret goes first: the change is then still
    # recorded, and calling this again finishes the work.
    #
    # @return [Boolean] true when a change was waiting
    def cancel_pending_email_change!
      email_change_generation.delete!

      # `.value`, not `.to_s`: Familia::StringKey#to_s returns the object's
      # inspect string when the value is empty, which reads as a live token.
      token = pending_email_change.value.to_s
      Onetime::Secret.find_by_identifier(token)&.destroy! unless token.empty?

      pending_email_change.delete!
      pending_email_delivery_status.delete!
      return false if token.empty?

      auth_logger.info '[customer] Pending email change cancelled', { customer: extid }
      true
    end

    # Allowlist of fields accessible via hash-like [] access.
    # This restricts access to prevent arbitrary method invocation.
    # See Otto's RouteAuthWrapper#extract_user_roles for usage context.
    HASH_ACCESSIBLE_FIELDS = [
      :role, :roles, :email, :custid, :objid, :user_id, :planid, :locale, :created
    ].freeze

    # Hash-like accessor for Otto's RouteAuthWrapper#extract_user_roles
    #
    # Otto expects user objects to support hash-like access via [] method.
    # This allows Otto to extract roles from the user object when metadata
    # is not available or as a fallback mechanism.
    #
    # Security: Only allowlisted fields can be accessed. This prevents
    # arbitrary method invocation that was previously possible via send().
    #
    # @param key [Symbol, String] Field name to access
    # @return [Object, nil] Field value or nil if field not in allowlist
    def [](key)
      key = key.to_sym if key.is_a?(String)
      return nil unless HASH_ACCESSIBLE_FIELDS.include?(key)

      # Handle :roles as an alias for :role (Otto expects roles array)
      key = :role if key == :roles

      send(key)
    end

    # Saves the customer object to the database.
    #
    # @raise [Onetime::Problem] If attempting to save an anonymous customer.
    # @return [Boolean] Returns true if the save was successful.
    #
    # This method overrides the default save behavior to prevent
    # anonymous customers from being persisted to the database.
    #
    # TODO: If familia gave us validators we could remove this guard logic
    # and the custom save method altogether.
    def save(**)
      raise Onetime::Problem, "Anonymous cannot be saved #{self.class} #{dbkey}" if anonymous?

      super
    end

    # Write the named fields, and the `updated` stamp, and nothing else.
    #
    # For every writer that changes a customer it loaded earlier. `save`
    # writes back the whole hash this instance loaded, so a suspension, a new
    # password, a role or an API key that another process wrote after the load
    # would be reverted without a trace. Unique indexes on the named fields
    # are still checked and maintained, and so is the role index.
    #
    # The lookups by objid and by extid are written too, as `save` does. They
    # follow from the identity, which never changes, so they cannot undo
    # anything, and a sign-up whose second write failed has no extid lookup
    # until a later write of its record adds it.
    #
    # A record that was removed since the load is not written. One that is
    # removed during this call has no identity after the write: what the write
    # left of it is deleted again.
    #
    # @param field_names [Array<Symbol>] fields already set on this instance;
    #   none writes the `updated` stamp alone
    # @return [Boolean] true once the fields are written
    # @raise [Onetime::Problem] for an anonymous customer
    # @raise [Onetime::RecordNotFound] when the record no longer exists
    # @raise [Familia::RecordExistsError] if another customer has the value of
    #   a named unique-indexed field
    # @see Onetime::Organization#persist_fields!
    def persist_fields!(*field_names)
      raise Onetime::Problem, "Anonymous cannot be saved #{self.class} #{dbkey}" if anonymous?
      raise Onetime::RecordNotFound, 'Customer no longer exists' unless stored_identity?

      self.updated = Familia.now
      self.class.objid_lookup[objid] = identifier
      self.class.extid_lookup[extid] = identifier
      save_fields(*field_names, :updated)
      return true if stored_identity?

      discard_partial_record
      raise Onetime::RecordNotFound, 'Customer was removed during the write'
    end

    def apitoken?(value)
      return false if apitoken.to_s.empty? || value.to_s.empty?

      Rack::Utils.secure_compare(apitoken, value)
    end

    # Does the stored record say whose it is? #persist_fields! is never given
    # these two fields, so a hash that it created again has neither.
    # @return [Boolean]
    def stored_identity?
      dbclient.hmget(dbkey, 'objid', 'custid').any?
    end
    private :stored_identity?

    # Delete what a write of named fields left of a removed record. The email
    # index entry goes only while it names this customer: the address can
    # belong to a new account by now.
    def discard_partial_record
      dbclient.del(dbkey)
      self.class.instances.remove(identifier)
      self.class.objid_lookup.remove_field(objid)
      self.class.extid_lookup.remove_field(extid)
      self.class.email_index.release_field(email, objid) unless email.to_s.empty?
      remove_from_class_role_index
    end
    private :discard_partial_record

    class << self
      attr_reader :values, :dummy

      # The ONE per-customer organization-creation lock key. Every creator
      # (OrganizationAPI CreateOrganization and Auth EnsureDefaultWorkspace)
      # takes a Familia::Lock on this same key, so a default-workspace
      # provision and a user-initiated org create for the same customer
      # serialize against each other: Organization.create! is not atomic
      # (index reserve → save → add member), and a second creator classifying
      # the first one's half-built org is what latched permanent 409s. Defined
      # once here so the call sites cannot drift onto different keys.
      #
      # @param objid [String] the customer's objid
      # @return [String]
      def org_creation_lock_key(objid)
        "customer:#{objid}:org_creation_lock"
      end

      def create!(email = nil, **kwargs)
        # Handle both positional email argument (legacy) and keyword argument
        email ||= kwargs[:email] || kwargs['email']

        # Normalize email to lowercase for consistent storage and Redis lookups.
        # Redis hash keys (unique_index :email) are case-sensitive, so we must
        # store emails consistently lowercase. Uses NFC normalization for
        # consistent Unicode representation and :fold for proper case folding
        # of international characters.
        email = OT::Utils.normalize_email(email)

        loggable_email = OT::Utils.obscure_email(email)
        raise Familia::Problem, 'email is required' if email.empty?

        # An entry whose record is gone does not hold the address (see
        # release_stale_email_index); any other entry does.
        if email_exists?(email) && !release_stale_email_index(email)
          raise Familia::RecordExistsError, "Customer exists #{loggable_email}"
        end

        Onetime.auth_logger.info 'Creating customer',
          {
            email: loggable_email,
            kwargs: kwargs.keys,
            action: 'create',
          }

        # Ensure email is in kwargs for super
        kwargs[:email] = email
        cust           = super(**kwargs)

        # We need to explicitly call save which is obviously duplicative. The
        # built-in create! uses save_if_not_exists which for some reason is not
        # updating all unique indexes (only objid?). Likely an upstream bug.
        cust.save

        Onetime.auth_logger.info 'Customer created successfully',
          {
            customer_id: cust.custid,
            email: loggable_email,
            role: cust.role,
            action: 'create',
            result: :success,
          }

        # Count the signup in today's daily-trend bucket (admin dashboard).
        # Every signup path (canonical signup, SSO JIT, billing welcome,
        # account create) funnels through create!, so counting here catches
        # them all. Fire-and-forget: DailyMetric.increment swallows its own
        # errors and can never fail the signup.
        Onetime::DailyMetric.increment(:signups)

        cust
      end

      def load_by_extid_or_email(extid_or_email)
        find_by_extid(extid_or_email) || find_by_email(extid_or_email)
      end

      def email_exists?(email)
        Customer.email_index.key?(email)
      end

      # Remove the email_index entry for +email+ when the customer it names
      # no longer exists, so the address can be used again.
      #
      # The index is a class-level hash with no TTL. A customer hash that
      # expired by key TTL (0.27.0 gave unverified sign-ups one) or was
      # deleted without destroy! leaves its entry behind, and create!
      # refused that address from then on.
      #
      # Two checks keep this from removing an entry that is in use:
      #
      #   - Familia writes the index entry before it writes the hash, so a
      #     sign-up still being written also reads as an entry with no
      #     record. The objid is a UUIDv7 and carries its creation time; an
      #     entry younger than STALE_EMAIL_INDEX_GRACE is left alone, and so
      #     is one whose objid has no readable time.
      #   - The delete is conditional on the entry still naming the objid
      #     read here (Familia::HashKey#release_field), so an entry another
      #     sign-up wrote in the meantime is not touched.
      #
      # @param email [String] normalized address
      # @param now [Numeric] epoch seconds the entry's age is measured from
      # @return [Boolean] true when a stale entry was removed
      def release_stale_email_index(email, now: Familia.now.to_f)
        objid = email_index[email].to_s
        return false if objid.empty? || exists?(objid)

        claimed_at = objid_timestamp(objid)
        return false if claimed_at.nil? || now.to_f - claimed_at < STALE_EMAIL_INDEX_GRACE

        released = email_index.release_field(email, objid).to_i == 1
        if released
          Onetime.auth_logger.warn 'Released a stale email index entry',
            {
              email: OT::Utils.obscure_email(email),
              stale_objid: objid,
              action: 'release_stale_email_index',
            }
        end
        released
      end

      # The creation time a UUIDv7 objid carries (its first 48 bits are
      # Unix milliseconds).
      #
      # @return [Float, nil] epoch seconds; nil for any other identifier form
      def objid_timestamp(objid)
        hex = objid.to_s.delete('-')
        return nil unless hex.match?(/\A\h{32}\z/) && hex[12] == '7'

        hex[0, 12].to_i(16) / 1000.0
      end

      def count
        instances.count # e.g. zcard dbkey
      end

      # Create a dummy customer with realistic passphrase for timing consistency.
      # Uses argon2id to match the algorithm used for real password verification,
      # ensuring timing attacks cannot distinguish between existing and
      # non-existing users based on hash algorithm differences.
      def dummy
        @dummy ||= begin
          dummy_cust                       = new(role: 'anon')
          dummy_cust.passphrase_encryption = '2'
          dummy_cust.passphrase            = ::Argon2::Password.create(
            SecureRandom.hex(16),
            dummy_cust.argon2_hash_cost,
          )
          dummy_cust.freeze
        end
      end
    end
  end
end

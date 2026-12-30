# lib/onetime/models/custom_domain/identity_guard.rb
#
# frozen_string_literal: true

module Onetime
  class CustomDomain < Familia::Horreum
    # Keeps the ASCII display-domain claim in step with what is stored.
    #
    # ascii_display_domain_index holds one entry per DNS name (the A-label
    # form), so the Unicode and A-label spellings of a name cannot both be
    # registered. create! takes that claim before it saves. This module covers
    # every other write:
    #
    # - A full write (save, commit_fields, save_if_not_exists!) of a record
    #   that is not stored yet gets create!'s canonical-host check
    #   (refuse_canonical_overlap!), then claims the ASCII name, and
    #   refuses when the name belongs to another record or has no A-label
    #   form. A claim this write created is released again if the write
    #   does not land. create! has already claimed the name, so here the
    #   claim is :owned and stays create!'s to release.
    # - A full write of a stored record passes through unchanged when its
    #   identity fields match what is stored, without reading the ASCII
    #   index. Records registered before the index existed have no entry and
    #   keep saving normally. When the identity fields differ, the write is
    #   refused: there is no rename.
    # - atomic_write is refused for a record that is not stored yet, and
    #   refuses an identity change made inside its block.
    # - Partial writes (save_fields, multi_field_update,
    #   multi_field_fast_write, the fast writers such as status!) are
    #   refused when they name an identity field or org_id, and refused for a
    #   copy of a removed or moved record (see below). Run them outside
    #   a Familia transaction or pipeline. Only this instance's own
    #   atomic_write has already checked the record under WATCH.
    #
    # Stored values are read with HMGET and compared with the in-memory
    # values. Dirty tracking cannot be used: new and the loaders set fields
    # and then clear the dirty flags.
    #
    # A stored record is written under WATCH of its key, with the read and
    # the write on one pinned connection. A record that destroy! removes
    # between the read and the write is not stored again: Redis discards the
    # EXEC, the read runs again, finds nothing, and the write is refused.
    # A record another writer changed in between is read and written again.
    # Without a connection pool (the boot stopped before the pool was set up,
    # which a bin/ots command and the console can go on after) the WATCH and
    # the MULTI may use two connections, so a guarded write is refused with
    # Onetime::Problem. The guard ends with UNWATCH, so a caller must not hold
    # its own WATCH on the pinned connection across a full write.
    #
    # The WATCH only covers a destroy! that runs during the write. A copy
    # that came from a stored record (loaded by a finder or load_multi,
    # refreshed, or written once by a full write) and whose key is gone by
    # the time it is written is refused the same way, instead of being
    # treated as a new record: writing it would store the hash again, with
    # its old organization and verification, without the organization
    # listing and sibling configs destroy! removed, and take the index
    # entries destroy! released. VerifyDomain works on such a copy for the
    # length of its DNS and provider calls. The copy is marked when it is
    # hydrated (instantiate_from_hash, refresh!) and when the guard sees it
    # stored. Only a record built with new, never stored, takes the
    # new-record path.
    #
    # A partial write of such a copy is refused too: Familia writes the
    # named fields and lists the record in instances again whether or not
    # its key exists, which would leave a hash of those fields alone
    # (FetchDomainFavicon's outcome, SetValidationStrategy, VerifyDomain's
    # result). The read and transactional write share
    # a pinned connection and WATCH; fast writers on loaded copies use the
    # same transactional path instead of a bare HSET. Like Familia's
    # fast writers, they return true for both inserts and overwrites,
    # leave the expiration alone and read raw bytes when given no value.
    #
    # A copy of a record that moved to another organization since it was
    # read is refused the same way. The copy keeps the org_id it was loaded
    # with, or last wrote itself; every write compares it with the stored
    # org_id, in the read the write makes anyway (the HMGET of the identity
    # fields, or of the partial-write check). A full write would put the
    # old organization back (Domains::Transfer moved the record meanwhile),
    # and a partial write would change, on the old organization's behalf, a
    # record that now belongs to another. Domains::Transfer itself writes
    # from a copy whose stored org_id is still the one it loaded. org_id is
    # written only by full writes, atomic_write and move_to_organization,
    # which record the value they wrote; a partial write that names it is
    # refused.
    #
    # A removal (Domains::Teardown) deletes a record in several transactions
    # and cannot check its name lock in each. It first marks the record
    # (mark_removal_started), in a write that needs the lock, and from then
    # on every write that would give the record an organization is refused:
    # move_to_organization, an adoption (CustomDomain.claim_orphaned_domain),
    # and a full write or atomic_write that changes org_id. So is a write
    # that lists the record in an organization (list_in_organization). Each
    # reads the mark after WATCH on the record key. Without this, a removal that
    # stalled past the lock's TTL could delete a record another organization
    # had just been given. Other writes are not affected by the mark.
    #
    # A stale copy raises Onetime::RecordNotFound, so a request that loaded
    # the record before the removal or the move answers 404. An unrelated
    # transaction or pipeline raises Familia::OperationModeError before
    # queuing a partial write. Its reads would only return futures.
    #
    # Raw hash commands (hset, hmset, remove_field) are not guarded: they are
    # the plumbing the writers above use inside their own transactions.
    # Writes to the related keys (brand, logo, icon) are not guarded either:
    # a copy of a removed or moved record can still write those keys.
    # UpdateDomainBrand (save_brand_settings), RemoveDomainImage
    # (remove_uploaded_image) and UpdateDomainImage (save_uploaded_image)
    # write them in the guarded transaction that stores the record's
    # timestamp, so the stale-copy check and the related writes are one EXEC.
    # FetchDomainFavicon writes the related keys separately.
    #
    # Prepended so the fast writers Familia generates for each field can be
    # wrapped, and so the guard runs before CustomDomain#save's own checks.
    # rubocop:disable-next Metrics/ModuleLength
    module IdentityGuard
      # The fields derived from, or equal to, the domain name.
      IDENTITY_FIELDS = [:display_domain, :base_domain, :subdomain, :trd, :tld, :sld].freeze

      # The fields the TXT result of a domain check decides
      # (store_check_result).
      OWNERSHIP_FIELDS = [
        :ownership_verified, :verified_by_override, :verified_confirmed_at, :verified_unconfirmed_since,
        :ownership_lookup_at, :unconfirmed_lookup_at
      ].freeze

      # `resolving` as a status read found it, and when that read started.
      STATUS_READ_FIELDS = [:resolving, :resolving_read_at].freeze

      # What store_check_result found stored when it wrote.
      #
      # before [CustomDomain, nil] the record as stored before the write; nil
      #   when no TXT result was given
      # superseded [Boolean] a later lookup's result was stored, so this
      #   one's was not
      CheckWrite = Data.define(:before, :superseded)

      # Fields a partial write may not name.
      FULL_WRITE_ONLY_FIELDS = (IDENTITY_FIELDS + [:org_id]).freeze

      # Every loader (find_by_identifier, load_multi, load_multi_by_keys and
      # their aliases) builds its instances here. The instance is marked as
      # a copy of a stored record, with the org_id it was loaded with.
      module ClassMethods
        def instantiate_from_hash(...)
          super.tap { |instance| instance.send(:mark_synced!) }
        end

        # The time by the datastore's clock, which all hosts that check
        # domains share.
        #
        # @return [Integer] microseconds since the epoch
        def datastore_microseconds
          seconds, microseconds = dbclient.time
          (seconds * 1_000_000) + microseconds
        end

        # Whether a stored time is +time+ or later. A stored time ahead of the
        # datastore's clock (the clock was set back, or the data comes from
        # another server) orders nothing: what is stored with it would
        # otherwise stay until the clock caught up.
        #
        # @param stored [Integer, nil] datastore_microseconds
        # @param time [Integer, nil] datastore_microseconds
        def stored_since?(stored, time)
          return false if stored.nil? || time.nil? || stored < time

          stored <= datastore_microseconds
        end
      end

      def self.prepended(base)
        base.singleton_class.prepend(ClassMethods)
        guard_fast_writers(base)
      end

      # Wraps the fast writer of every field defined so far (all of
      # CustomDomain's fields are defined before the prepend) except the
      # identity fields and org_id, which have their own wrappers below. A
      # fast writer given no value is a read (HGET) and passes through.
      def self.guard_fast_writers(base)
        base.field_types.each_value do |field_type|
          name = field_type.fast_method_name
          next if name.nil? || FULL_WRITE_ONLY_FIELDS.include?(field_type.name)

          define_method(name) do |*args|
            return super(*args) if fast_writer_read?(args) || args.size != 1 || !stored_record? ||
                                   Fiber[:custom_domain_atomic_write_guard].equal?(self)

            # Familia's fast writer uses a bare HSET. Route loaded copies
            # through its transactional writer so the WATCH below can stop a
            # removal or transfer between our read and the field write.
            # CoercingFieldType wraps the original fast writer; this wrapper
            # runs before it, so apply the same conversion here.
            value  = field_type.respond_to?(:coerce) ? field_type.coerce(args.first) : args.first
            return super(*args) if value.nil?

            result = multi_field_update(**{ field_type.name => value, update_expiration: false })
            result.successful?
          end
        end
      end
      private_class_method :guard_fast_writers

      # Familia refresh! does not raise for a missing key (its EXISTS check
      # reads an Integer, which is always truthy); it reads no fields and
      # returns the names of the fields it set. The copy is marked only when
      # it read some, so a new object refreshed against a missing key stays
      # a new record.
      def refresh!(...)
        result      = super
        read_fields = result.is_a?(Array) ? result.any? : exists?
        mark_synced! if read_fields
        result
      end

      def save(...)
        guard_identity_full_write { super }
      end

      def commit_fields(...)
        guard_identity_full_write { super }
      end

      def save_if_not_exists!(...)
        guard_identity_full_write(create_only: true) { super }
      end

      def atomic_write(update_expiration: true, watch_keys: nil, pre_check: nil)
        return super if Fiber[:familia_transaction] # Familia refuses the nesting itself

        with_guarded_connection do
          stored = stored_identity
          if stored.nil?
            if stored_record?
              OT.lw "[CustomDomain] Refused atomic_write to #{extid}: the record was removed"
              raise Onetime::RecordNotFound, 'The custom domain no longer exists'
            end

            raise Onetime::Problem,
              'A custom domain is created with create! or save, not atomic_write'
          end
          refuse_moved_copy!(stored[:org_id], 'atomic_write')
          mark_stored!

          # Familia checks again after WATCH and retries its MULTI when the
          # record changes. Include this key even when the caller watches other
          # keys, and preserve the caller's pre-check.
          watched_check  = proc do
            stored = stored_identity
            if stored.nil?
              raise Onetime::RecordNotFound, 'The custom domain no longer exists'
            end

            refuse_moved_copy!(stored[:org_id], 'atomic_write')
            pre_check&.call
          end
          # Orphan adoption has already WATCHed this key on the pinned
          # connection and refuses the adoption when EXEC is discarded. Watching
          # it here too would hand the write to Familia's retry, which reads
          # again and goes ahead.
          external_watch = Fiber[:custom_domain_external_watch].equal?(self)
          keys           = external_watch ? watch_keys : [dbkey, *Array(watch_keys)].uniq
          check          = external_watch ? pre_check : watched_check
          result         = super(update_expiration: update_expiration, watch_keys: keys, pre_check: check) do
            previous                                 = Fiber[:custom_domain_atomic_write_guard]
            Fiber[:custom_domain_atomic_write_guard] = self
            block_result                             = yield
            # Inside the MULTI: compares with the values read above, no reads here.
            refuse_identity_change!(stored)
            refuse_stored_owner_change_during_removal!(stored)
            block_result
          ensure
            Fiber[:custom_domain_atomic_write_guard] = previous
          end
          mark_synced! if write_landed?(result)
          result
        end
      end

      def save_fields(*names, **)
        refuse_identity_partial_write!(names)
        guard_partial_write { super }
      end

      # Keep the timestamp, image and derived cache in one EXEC. A full
      # atomic_write would also persist unrelated fields loaded before upload.
      def save_uploaded_image(field, attributes, lease:)
        raise ArgumentError, 'Unknown domain image' unless [:logo, :icon].include?(field)
        raise Onetime::RecordNotFound, 'The custom domain no longer exists' unless stored_record?

        lease.with_write_guard do |key, check_token|
          guard_partial_write(watch_keys: [key], pre_check: check_token) do
            transaction do
              image = public_send(field)
              image.update(attributes)
              image.remove_field('encoded_favicon')
              hset('updated', serialize_value(OT.now.to_i))
            end
          end
        end
      end

      # Brand settings and the record's timestamp in one EXEC, under the
      # WATCH of the record key and after the stale-copy check. A nil value
      # removes its key.
      #
      # A record removed or moved since this copy read it is refused and its
      # brand hash is left as it is. destroy! deletes the record and its
      # related keys in one MULTI, and Domains::Transfer writes org_id to
      # the record; either one discards this EXEC, and the check then runs
      # again. A save in place of this would write back every scalar field
      # as this copy loaded it (a check result stored since, for one), and
      # brand writes after it would run with no check at all.
      #
      # @param settings [Hash{String => Object, nil}]
      # @raise [Onetime::RecordNotFound] for a copy of a removed or moved record
      # @raise [Familia::OptimisticLockError] when the record changed at
      #   every one of ATTEMPTS tries; nothing was written
      def save_brand_settings(settings)
        write_related_keys do
          settings.each { |key, value| value.nil? ? brand.remove(key) : brand[key] = value }
        end
      end

      # Delete a stored image (the whole hash key) and store the record's
      # timestamp, in one EXEC guarded as in save_brand_settings.
      #
      # @param field [Symbol] :logo or :icon
      def remove_uploaded_image(field)
        raise ArgumentError, 'Unknown domain image' unless [:logo, :icon].include?(field)

        write_related_keys { public_send(field).delete! }
      end

      # The write Domains::Transfer makes when it moves a record from one
      # organization to another: org_id and the timestamp, in one EXEC with
      # the commands the block queues (both organization listings, the
      # owners index). No other field of this copy is written, so a check
      # result stored since the copy was read stays as it is. atomic_write
      # in its place would write back every scalar field as this copy
      # loaded it.
      #
      # Guarded like a partial write: the record key is watched together
      # with +watch_keys+, and the stale-copy check and +pre_check+ run
      # after WATCH on every attempt. In memory, org_id and updated change
      # once the EXEC went through, and the copy then counts as loaded for
      # the new organization.
      #
      # The former organization's SSO ends in the same transaction
      # (#start_new_ownership). Not when the record already has this
      # organization: nothing changes hands then.
      #
      # @param new_org_id [String] objid of the organization taking the record
      # @param watch_keys [Array<String>] keys to watch besides the record key
      # @param pre_check [#call, nil] called with the connection after WATCH
      # @yield queues the related writes inside the MULTI
      # @raise [Onetime::RecordNotFound] for a copy of a removed or moved record
      # @raise [Onetime::Problem] when a removal of the record has started
      # @raise [Familia::OptimisticLockError] when a watched key changed at
      #   every one of ATTEMPTS tries; nothing was written
      def move_to_organization(new_org_id, watch_keys: [], pre_check: nil)
        raise ArgumentError, 'An organization is required' if new_org_id.to_s.empty?
        raise Onetime::RecordNotFound, 'The custom domain no longer exists' unless stored_record?

        changes_hands = org_id.to_s != new_org_id.to_s
        generation    = nil
        check         = ->(conn) {
          refuse_new_owner_during_removal!
          pre_check&.call(conn)
          generation = stored_ownership_generation + (changes_hands ? 1 : 0)
        }
        now           = OT.now.to_i
        result        = guard_partial_write(watch_keys: watch_keys, pre_check: check) do
          transaction do
            yield
            hset('org_id', serialize_value(new_org_id))
            hset('updated', serialize_value(now))
            start_new_ownership(generation) if changes_hands
            touch_instances!
          end
        end
        self.org_id   = new_org_id
        self.updated  = now

        self.ownership_generation = generation
        clear_dirty!(:org_id, :updated, :ownership_generation)
        mark_synced!
        result
      end

      # The ownership generation as stored now, not as this copy loaded it.
      #
      # @return [Integer] 0 for a record that never changed organization
      def stored_ownership_generation
        deserialize_value(hget('ownership_generation'), field_name: :ownership_generation).to_i
      end

      # Whether the record still has the organization this copy was loaded
      # with, and had it without a break. org_id alone does not say so: a
      # domain can come back to an organization it left.
      #
      # @return [Boolean]
      def ownership_unchanged?
        stored_state_for_org == :stored && stored_ownership_generation == ownership_generation.to_i
      end

      # Queues what a change of organization ends, in the MULTI that writes
      # the new org_id: the former organization's SSO configuration and its
      # sign-in outcome are deleted and the generation is stored. Together,
      # because the configuration decides whose provider may sign people in to
      # the organization the domain has: an interrupted move must not leave
      # one without the other.
      #
      # @param generation [Integer] stored_ownership_generation + 1, read
      #   after WATCH on the record key
      # @return [void]
      def start_new_ownership(generation)
        hset('ownership_generation', serialize_value(generation))
        Onetime::CustomDomain::SsoConfig.queue_removal(identifier)
        nil
      end

      # Adds the record to an organization's domains collection
      # (Organization#add_domain, which Domains::Repair uses to list a record
      # in its own organization again). The listing is another key than the
      # record, so it is written in the guarded transaction: a record that a
      # removal has marked, or deleted since this copy was read, is not
      # listed. No field of the record is written.
      #
      # @param org [Onetime::Organization]
      # @yield reads that decide whether to list the record, made after WATCH
      #   on every attempt; raising refuses the write
      # @raise [Onetime::RecordNotFound] for a copy of a removed or moved
      #   record, and for a record that was never stored
      # @raise [Onetime::Problem] when a removal of the record has started
      # @raise [Familia::OptimisticLockError] when a watched key changed at
      #   every one of ATTEMPTS tries; nothing was written
      def list_in_organization(org)
        raise Onetime::RecordNotFound, 'The custom domain no longer exists' unless stored_record?

        check = ->(_conn) {
          refuse_new_owner_during_removal!
          yield if block_given?
        }
        guard_partial_write(watch_keys: [participations.dbkey], pre_check: check) do
          transaction { add_to_organization_domains(org, Familia.now.to_f) }
        end
      end

      # Takes the record out of the domains collection of an organization it
      # does not belong to (the repair of bin/ots domains doctor). Written in
      # the guarded transaction: a move that gives the record to +org+ after
      # this copy was read makes the listing its own, and is refused here.
      #
      # @param org [Onetime::Organization]
      # @return [Boolean] whether the collection had the record
      # @raise [Onetime::RecordNotFound] for a copy of a removed or moved
      #   record, and for a record that was never stored
      # @raise [Familia::OptimisticLockError] when a watched key changed at
      #   every one of ATTEMPTS tries; nothing was written
      def unlist_from_organization(org)
        raise Onetime::RecordNotFound, 'The custom domain no longer exists' unless stored_record?

        result = guard_partial_write(watch_keys: [participations.dbkey]) do
          transaction { remove_from_organization_domains(org) }
        end
        [true, 1].include?(result.results.first)
      end

      # Stores what a check of the domain found (Operations::VerifyDomain), in
      # one EXEC: the fields in +status+ as given, and the ownership fields
      # its TXT result changes. No other field of this copy is written, so
      # what another writer stored since the copy was read stays.
      #
      # Of two TXT lookups, the later one decides ownership. Two checks can
      # overlap, and each looks up before it can take the name lock, so the
      # one that saves last may have looked up first. The comparison is made
      # after WATCH on every attempt, against the record as stored, and so
      # are the decisions that depend on what is stored (an operator
      # override, the confirmation window). A superseded result changes no
      # ownership field.
      #
      # It makes CHECK_ATTEMPTS tries, more than other writes: a failed
      # check withdraws ownership_verified, and writers that change other
      # fields of the record must not be able to prevent that.
      #
      # With +lease+ the write is made only while the lock is still the
      # caller's, as in mark_removal_started. In memory, the written fields
      # change once the EXEC went through, and with +txt_result+ the
      # ownership fields then read as stored.
      #
      # display_domain_index is treated as in a save: a missing entry for the
      # name is added, and a record whose name the index gives to another
      # record is refused. Such a record gets no status and no confirmation
      # (both would count for its organization), but ownership_verified is
      # stored before the refusal, so a failed check still withdraws it.
      #
      # @param status [Hash{Symbol => Object}] fields to write; nil removes one
      # @param txt_result [Operations::VerifyDomain::TxtResult, nil]
      # @param lease [Onetime::Operations::SenderIdentityLease, nil] the
      #   caller's lease on the name lock
      # @param lost [Onetime::Operations::SenderIdentityLease::Lost, nil] for
      #   a check that lost its lease: a pass is then stored only when it
      #   replaces an override, and +status+ only when no later read of the
      #   status is stored. The record decides both, not this copy: an
      #   operator can have removed the verification since it was loaded.
      # @return [CheckWrite]
      # @raise [Onetime::RecordNotFound] for a copy of a removed or moved
      #   record, and for a record that was never stored
      # @raise [Onetime::Operations::SenderIdentityLease::Lost] when the lock
      #   expired or another change has it: nothing was written. +lost+ for a
      #   pass that is not stored: nothing was written but +status+
      # @raise [Familia::RecordExistsError] when the index gives the name to
      #   another record
      # @raise [Familia::OptimisticLockError] when a watched key changed at
      #   every one of CHECK_ATTEMPTS tries; nothing was written
      def store_check_result(status, txt_result: nil, lease: nil, lost: nil)
        raise Onetime::RecordNotFound, 'The custom domain no longer exists' unless stored_record?

        status = status.merge(updated: OT.now.to_i)
        return write_check_result(status, txt_result, lost: lost) unless lease

        lease.with_write_guard do |lock_key, check_token|
          write_check_result(status, txt_result, watch_keys: [lock_key], pre_check: check_token)
        end
      end

      # The first write of a removal (Domains::Teardown), made before
      # anything is deleted: stores the time in removal_started_at. From then
      # on the record is not given another organization (see the module
      # comment).
      #
      # Written only while the removal has the name lock: the lock key is
      # watched with the record key and the lease token is checked after
      # WATCH. A mark an earlier removal left is kept as it is.
      #
      # @param lease [Onetime::Operations::SenderIdentityLease] the removal's
      #   lease on the name lock
      # @return [Boolean] whether this call wrote the mark; false when the
      #   record had one
      # @raise [Onetime::Operations::SenderIdentityLease::Lost] when the lock
      #   expired or another change has it; nothing was written
      # @raise [Onetime::RecordNotFound] for a copy of a removed or moved record
      # @raise [Familia::OptimisticLockError] when a watched key changed at
      #   every one of ATTEMPTS tries; nothing was written
      def mark_removal_started(lease:)
        result = write_removal_mark(lease) { hsetnx('removal_started_at', serialize_value(OT.now.to_i)) }
        [true, 1].include?(result.results.first)
      end

      # Takes the mark back after a removal that failed, under the same
      # guards as mark_removal_started. The record can then be moved or
      # adopted again.
      def clear_removal_mark(lease:)
        write_removal_mark(lease) { remove_field('removal_started_at') }
        nil
      end

      # Refuses to give this record an organization once a removal has marked
      # it. Call it after WATCH on the record key and before the MULTI: a
      # removal that marks the record in between then discards the write.
      #
      # A bare Onetime::Problem: the message is written for the operator, and
      # the operator endpoints answer it as a form error. It names the record
      # and does not say to remove the domain: when two records have this
      # name, `domains remove NAME` can find, and delete, the other one. Only
      # `domains doctor --all` is sure to read this record.
      #
      # @param mark [String, nil] removal_started_at as stored; read here
      #   when not given
      # @raise [Onetime::Problem] when the record has a mark
      def refuse_new_owner_during_removal!(mark = hget('removal_started_at'))
        return if mark.nil?

        OT.lw "[CustomDomain] Refused to give #{extid} an organization: its removal started at #{mark}"
        raise Onetime::Problem,
          "#{display_domain} is being removed (record #{objid}). If the removal stopped, " \
          'bin/ots domains doctor --all prints the command that finishes it.'
      end

      def multi_field_update(**fields)
        guard_multi_field_write(fields) { super }
      end

      def multi_field_fast_write(**fields)
        guard_multi_field_write(fields) { super }
      end

      # Capture the transaction result that save_fields and
      # multi_field_fast_write otherwise hide behind their self return. An
      # aborted EXEC applied no commands and must be retried or refused.
      def transaction(...)
        result           = super
        capture          = Fiber[:custom_domain_partial_transaction]
        capture[:result] = result if capture && capture[:record].equal?(self)
        result
      end

      FULL_WRITE_ONLY_FIELDS.each do |name|
        # With no value the fast writer is a read (HGET); only a write is refused.
        define_method(:"#{name}!") do |*args|
          refuse_identity_partial_write!([name]) unless fast_writer_read?(args)
          super(*args)
        end
      end

      # Reads and writes of a stored record before the guard gives up on a
      # key that keeps changing under it.
      ATTEMPTS = 3

      # The same for store_check_result. One try takes a few milliseconds.
      CHECK_ATTEMPTS = 50

      private

      def guard_multi_field_write(fields, &)
        values = fields.except(:update_expiration)
        refuse_identity_partial_write!(values.keys)
        return guard_partial_write(&) unless Fiber[:custom_domain_atomic_write_guard].equal?(self)

        # Inside atomic_write the nested transaction returns a future.
        # Familia 2.13 queues the write but restores or skips the setters
        # until it sees a completed MultiResult. Keep the object in sync
        # so the outer full save cannot overwrite the queued values.
        # Exclude identifier setters, which would also change lookup keys.
        guard_rollback_safe_fields!(values.keys)
        queued = yield
        values.each { |name, value| public_send(:"#{name}=", value) }
        queued
      end

      # Queue the block's writes to this record's related keys, and the
      # record's timestamp, in one guarded transaction.
      def write_related_keys
        raise Onetime::RecordNotFound, 'The custom domain no longer exists' unless stored_record?

        guard_partial_write do
          transaction do
            yield
            hset('updated', serialize_value(OT.now.to_i))
          end
        end
      end

      # The compare-and-write of store_check_result.
      def write_check_result(status, txt_result, watch_keys: nil, pre_check: nil, lost: nil)
        index  = self.class.display_domain_index
        before = superseded = withheld = fields = named = nil
        decide = ->(conn) {
          pre_check&.call(conn)
          before = stored_for_comparison if txt_result

          fields, superseded, withheld = check_fields(before, status, txt_result, lost)

          fields = fields.to_h { |name, value| [name, coerce_field(name, value)] }
          named  = index.get(display_domain) || identifier
          fields = fields.slice(:ownership_verified, :ownership_lookup_at) unless named == identifier
        }
        guard_partial_write(watch_keys: watch_keys, pre_check: decide, attempts: CHECK_ATTEMPTS) do
          transaction do
            fields.each { |name, value| value.nil? ? remove_field(name) : hset(name, serialize_value(value)) }
            index.hsetnx(display_domain, identifier)
            touch_instances!
          end
        end

        # What the check does not write can have changed since this copy was
        # loaded, and the copy is what the caller answers with.
        synced  = [*OWNERSHIP_FIELDS, *STATUS_READ_FIELDS, :vhost, :vhost_fetch_failed_at]
        current = before ? synced.to_h { |name| [name, before.public_send(name)] } : {}
        current = current.merge(fields)
        current.each { |name, value| public_send(:"#{name}=", value) }
        clear_dirty!(*current.keys)
        raise Familia::RecordExistsError, dbkey unless named == identifier
        raise lost if withheld

        CheckWrite.new(before: before, superseded: superseded)
      end

      # What a check changes on the record as stored (see store_check_result).
      #
      # @return [Array(Hash, Boolean, Boolean)] the fields, whether a later
      #   lookup's result is stored, and whether a pass is left out because
      #   the check lost its lease
      # @raise [Onetime::Operations::SenderIdentityLease::Lost] when a pass is
      #   left out and nothing else is to be stored
      def check_fields(before, status, txt_result, lost)
        return [status, false, false] unless txt_result

        status     = status.except(*STATUS_READ_FIELDS) if lost && later_read_stored?(before, status)
        withheld   = !lost.nil? && txt_result.passed? && !txt_result.replaces_override?(before)
        superseded = later_lookup_stored?(before, txt_result)
        raise lost if withheld && !status.key?(:resolving)

        [withheld || superseded ? status : status.merge(txt_result.changes(before)), superseded, withheld]
      end

      # Read after WATCH, so a change made since discards the EXEC.
      def stored_for_comparison
        self.class.find_by_identifier(identifier) ||
          raise(Onetime::RecordNotFound, 'The custom domain no longer exists')
      end

      # Whether the stored result came from a later lookup than +txt_result+.
      #
      # Of two lookups with the same time a fail is kept.
      def later_lookup_stored?(stored, txt_result)
        time = stored.ownership_lookup_at
        return false unless txt_result.ordered? && self.class.stored_since?(time, txt_result.looked_up_at)

        time > txt_result.looked_up_at || !txt_result.failed?
      end

      # Whether the stored `resolving` came from a later read of the status
      # than the one in +status+.
      def later_read_stored?(stored, status)
        read_at = status[:resolving_read_at]
        stored.resolving_read_at != read_at && self.class.stored_since?(stored.resolving_read_at, read_at)
      end

      # The conversion a field's setter makes (see guard_fast_writers).
      def coerce_field(name, value)
        type = self.class.field_types.fetch(name)
        type.respond_to?(:coerce) ? type.coerce(value) : value
      end

      # One command on the removal mark, written while the lease's lock is
      # still the caller's (see mark_removal_started).
      #
      # @return [Familia::MultiResult]
      def write_removal_mark(lease, &)
        raise Onetime::RecordNotFound, 'The custom domain no longer exists' unless stored_record?

        lease.with_write_guard do |lock_key, check_token|
          guard_partial_write(watch_keys: [lock_key], pre_check: check_token) do
            transaction(&)
          end
        end
      end

      # @param watch_keys [Array<String>, nil] keys to watch besides the
      #   record key
      # @param pre_check [#call, nil] called with the connection after WATCH
      #   and the stale-copy check, on every attempt
      # @param attempts [Integer]
      def guard_partial_write(watch_keys: nil, pre_check: nil, attempts: ATTEMPTS)
        return yield unless stored_record?

        if Fiber[:familia_transaction] || Fiber[:familia_pipeline]
          return yield if !pre_check && Fiber[:custom_domain_atomic_write_guard].equal?(self)

          raise Familia::OperationModeError,
            'A stored custom domain cannot be partially written inside a transaction or pipeline. ' \
            'Write it separately or use setters inside its own atomic_write block.'
        end

        keys = [dbkey, *Array(watch_keys)].uniq
        with_guarded_connection do |conn|
          attempts.times do
            conn.watch(*keys)
            capture  = { record: self, result: nil }
            previous = Fiber[:custom_domain_partial_transaction]
            begin
              refuse_partial_write_of_stale_copy!
              pre_check&.call(conn)
              Fiber[:custom_domain_partial_transaction] = capture
              result                                    = yield
            ensure
              Fiber[:custom_domain_partial_transaction] = previous
              conn.unwatch
            end

            write = capture[:result]
            return result if write.is_a?(Familia::MultiResult) && write.successful?
            raise write.errors.first if write.is_a?(Familia::MultiResult) && write.errors?
            next if write.is_a?(Familia::MultiResult) && write.aborted?

            raise Familia::Problem, 'The partial custom domain write did not complete'
          end

          raise Familia::OptimisticLockError, "#{dbkey} changed during #{attempts} attempts"
        end
      end

      def guard_identity_full_write(create_only: false, &)
        # Familia refuses a save inside a transaction or pipeline; reads here
        # would only return futures.
        return yield if Fiber[:familia_transaction] || Fiber[:familia_pipeline]

        with_guarded_connection do |conn|
          result = nil
          ATTEMPTS.times do
            conn.watch(dbkey)
            begin
              stored = stored_identity
              if stored.nil?
                # Stored when this copy was loaded, or at the previous read:
                # destroy! took it in between. Writing now would store the
                # hash again, without the rest of the record (organization
                # listing, sibling configs, ASCII entry) that destroy!
                # removed. RecordNotFound, so a request that loaded the
                # record before the removal answers 404.
                if stored_record?
                  OT.lw "[CustomDomain] Refused to store #{extid} again: the record was removed"
                  raise Onetime::RecordNotFound, 'The custom domain no longer exists'
                end

                conn.unwatch
                return guard_new_record_full_write(&)
              end

              # Compared before mark_stored! and before the write: this copy's
              # org_id in memory may be the new one (Domains::Transfer).
              refuse_moved_copy!(stored[:org_id], 'a full write')
              mark_stored!

              # Familia retries create-only saves internally, without re-reading
              # this guard. Never let it recreate a record we observed as stored.
              raise Familia::RecordExistsError, dbkey if create_only

              refuse_identity_change!(stored)
              refuse_stored_owner_change_during_removal!(stored)
              result = yield
            ensure
              # No-op after EXEC; otherwise clears a WATCH that would follow
              # the connection back into the pool.
              conn.unwatch
            end
            if write_landed?(result)
              mark_synced!
              return result
            end
            # The EXEC was discarded: the key changed after the WATCH. Read
            # again; a destroyed record is refused above, a changed one is
            # written again.
          end

          raise Familia::OptimisticLockError, "#{dbkey} changed during #{ATTEMPTS} attempts"
        end
      end

      # WATCH, the read and the write must share one connection. Without a
      # pool Familia may answer each call with another client, so the pin
      # raises and nothing is written.
      #
      # @raise [Onetime::Problem] without a connection pool
      def with_guarded_connection
        Onetime.with_pinned_dbclient { yield dbclient }
      end

      def guard_new_record_full_write
        # A blank name has nothing to claim (save refuses it).
        return yield if display_domain.to_s.empty?

        # The same canonical-host check create! applies, before the claim.
        # It is given the name as stored, the string the claim is made for.
        self.class.refuse_canonical_overlap!(display_domain.to_s)
        ascii_name, created = claim_ascii_for_new_record!
        begin
          result = yield
        rescue StandardError
          release_claim_unless_stored(ascii_name) if created
          raise
        end
        if write_landed?(result)
          mark_synced!
        elsif created
          release_claim_unless_stored(ascii_name)
        end
        result
      end

      # Whether this copy came from a stored record: hydrated by a loader or
      # refresh!, or seen stored by the guard (including a full write of its
      # own that went through). A copy built with new and never written is
      # not one. See the module comment: such a copy is not stored again once
      # its key is gone.
      #
      # @return [Boolean]
      def stored_record?
        @identity_guard_stored == true
      end

      def mark_stored!
        @identity_guard_stored = true
      end

      # Marks this copy as one of a stored record whose stored org_id is the
      # one in memory now: just loaded (instantiate_from_hash, refresh!) or
      # just written by this copy (a full write or atomic_write that went
      # through). A copy never marked this way has no org_id to compare and
      # skips the moved-record check.
      def mark_synced!
        mark_stored!
        @identity_guard_org_id = org_id
      end

      # Releases a claim this write took, unless the record was stored after
      # all: a save can raise after its EXEC landed (the objid/extid lookup
      # writes run after it), and a failed MultiResult may still have
      # written the hash. When existence cannot be read the claim is kept,
      # so the name stays taken rather than open to a second record.
      def release_claim_unless_stored(ascii_name)
        return if exists?

        self.class.ascii_display_domain_index.release_field(ascii_name, identifier)
      rescue StandardError => ex
        OT.le "[CustomDomain] Kept the ASCII claim for #{extid}: #{ex.class}: #{ex.message}"
      end

      # @return [Hash{Symbol => String, nil}, nil] raw stored identity values,
      #   org_id and the removal mark, or nil when the record is not stored
      def stored_identity
        names = [*FULL_WRITE_ONLY_FIELDS, :removal_started_at]
        raw   = dbclient.hmget(dbkey, *names.map(&:to_s))
        return nil if raw.all?(&:nil?) && !exists?

        names.zip(raw).to_h
      end

      # For a full write or atomic_write that would store an organization
      # other than the stored one.
      def refuse_stored_owner_change_during_removal!(stored)
        return if stored[:removal_started_at].nil? || org_id.to_s.empty?
        return if stored_value_matches?(stored[:org_id], org_id, :org_id)

        refuse_new_owner_during_removal!(stored[:removal_started_at])
      end

      def refuse_identity_change!(stored)
        changed = IDENTITY_FIELDS.reject { |name| stored_value_matches?(stored[name], send(name), name) }
        return if changed.empty?

        OT.le "[CustomDomain] Refused identity change on #{extid}: #{changed.join(', ')}"
        raise Onetime::Problem, 'The domain name of a custom domain cannot be changed'
      end

      # One read in the common case (HMGET); EXISTS and HLEN only when the
      # stored name is missing.
      #
      # @raise [Onetime::RecordNotFound] for a copy of a stored record whose
      #   key is gone, or that moved to another organization since this copy
      #   read it (see the module comment)
      def refuse_partial_write_of_stale_copy!
        # Inside a transaction or pipeline a read returns a future.
        return if Fiber[:familia_transaction] || Fiber[:familia_pipeline]
        return unless stored_record?

        stored_name, stored_org = dbclient.hmget(dbkey, 'display_domain', 'org_id')
        if stored_name.nil? && !exists?
          OT.lw "[CustomDomain] Refused a partial write to #{extid}: the record was removed"
          raise Onetime::RecordNotFound, 'The custom domain no longer exists'
        end

        refuse_moved_copy!(stored_org, 'a partial write')
      end

      # @param raw_org [String, nil] org_id as stored (from HMGET)
      # @param write [String] the write refused, for the log line
      # @raise [Onetime::RecordNotFound] when the stored org_id is not the one
      #   this copy loaded or last wrote. The same answer as a removed record:
      #   to the organization that loaded it, the domain no longer exists.
      def refuse_moved_copy!(raw_org, write)
        return if stored_org_matches_synced?(raw_org)

        OT.lw "[CustomDomain] Refused #{write} to #{extid}: the record moved to another organization"
        raise Onetime::RecordNotFound, 'The custom domain no longer exists'
      end

      # Whether the stored org_id is the one recorded by mark_synced!. True
      # when nothing was recorded. An absent field, an empty value, JSON
      # null and a JSON empty string are all no organization. A stored
      # value matches as its serialised form or as the plain string a
      # pre-JSON record stored; it is decoded only when neither matches.
      #
      # @param raw [String, nil] org_id as stored
      # @return [Boolean]
      def stored_org_matches_synced?(raw)
        return true unless defined?(@identity_guard_org_id)

        synced = @identity_guard_org_id.to_s
        return synced.empty? if raw.nil? || raw.empty?
        return true if raw == serialize_value(synced) || raw == synced

        deserialize_value(raw, field_name: :org_id).to_s == synced
      end

      # A Redis::Future is a BasicObject with no nil?, so it is checked first.
      def fast_writer_read?(args)
        args.empty? || args.first.is_a?(Redis::Future) || args.first.nil?
      end

      def refuse_identity_partial_write!(names)
        named = names.map(&:to_sym) & FULL_WRITE_ONLY_FIELDS
        return if named.empty?

        raise Onetime::Problem,
          "#{named.join(', ')} can only be written by create! or a full save"
      end

      # A stored value (raw HGET string) matches the in-memory value when it is
      # its serialised form, the plain string a pre-JSON record stored, or
      # what loading that raw value produces. The last covers a pre-JSON
      # plain string that reads as a JSON number: "1e100" loads as 1.0e+100
      # and "1.50" as 1.5, so neither of the first two forms matches. It is
      # checked last because decoding a plain string that is not JSON logs.
      def stored_value_matches?(raw, value, name)
        return value.nil? if raw.nil?

        raw == serialize_value(value) ||
          raw == value.to_s ||
          deserialize_value(raw, field_name: name) == value
      end

      # @return [Array(String, Boolean)] ASCII name, and whether this call
      #   created the claim (and so must release it if the write fails)
      # @raise [Onetime::Problem] when another record holds the name, or the
      #   name has no A-label form
      def claim_ascii_for_new_record!
        ascii_name, claim = self.class.claim_ascii_display_domain(display_domain, identifier)
        return [ascii_name, claim == :created] if [:created, :owned].include?(claim)

        raise Onetime::Problem, 'Domain already registered'
      rescue Onetime::DomainValidation::AsciiHostname::ConversionError => ex
        raise Onetime::Problem, ex.message
      end

      def write_landed?(result)
        return result.successful? if result.is_a?(Familia::MultiResult)

        result == true
      end
    end
  end
end

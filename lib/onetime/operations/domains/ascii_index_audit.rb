# lib/onetime/operations/domains/ascii_index_audit.rb
#
# frozen_string_literal: true

# Domain-owned (app-scoped) diagnostic operation — see decision D3 in
# lib/onetime/operations/README.md. Lives alongside the incumbent domain ops in
# lib/onetime/operations, under the Domains:: namespace.

module Onetime
  module Operations
    module Domains
      # Compare every custom domain record with
      # CustomDomain.ascii_display_domain_index, the index that holds one
      # entry per DNS name (its lower-case A-label form) and that create! and
      # CustomDomain::IdentityGuard claim for new records.
      #
      # This audit reports where the index and the records disagree.
      # {AsciiIndexBackfill} acts on the result, and
      # `bin/ots domains doctor` reports it.
      #
      # READ-ONLY: no writes and no {Onetime::ColonelAuditEvent}.
      #
      # ## Categories
      #
      # One row per record:
      #
      #   :ok             the entry for the record's A-label names this record
      #   :missing        there is no entry for the record's A-label
      #   :collision      two or more records share the A-label; every record
      #                   in the group gets this category, whatever the entry
      #                   says. A record that is a :conflict for its own name
      #                   is not counted: it is to be removed whichever of
      #                   the others is kept
      #   :conflict       the entry names a different record that exists, or
      #                   the record's name is one of the install's own on
      #                   the wire, or under an anchor's base domain on the
      #                   wire only (CustomDomain.own_name_conflict),
      #                   whatever the entry says: entered into the index,
      #                   the record is found by a lookup of that name
      #   :stale          the entry names a record that no longer exists
      #   :unconvertible  the record's name is blank or has no A-label form
      #
      # Plus one entry per index field that no record row accounts for (its
      # key is no record's A-label):
      #
      #   :stale          it names a record that no longer exists
      #   :conflict       it names a record whose own name maps elsewhere
      #
      # ## Enumeration
      #
      # Records are found by SCAN over `custom_domain:*:object`, the pattern
      # the maintenance jobs use, rather than the `instances` sorted set: SCAN
      # also finds records that are missing from `instances`, and `instances`
      # adds only members whose records are gone. SCAN does not block the
      # server, and records are loaded in pipelined batches.
      class AsciiIndexAudit
        CATEGORIES = [:ok, :missing, :collision, :conflict, :stale, :unconvertible].freeze

        # Categories an operator has to resolve; the backfill never writes
        # them.
        ATTENTION_CATEGORIES = [:collision, :conflict].freeze

        SCAN_BATCH = 500

        # The index's name before it was renamed, the suffix of the backup
        # copy the runbook makes of it, and the migration that moves both to
        # the current name.
        LEGACY_INDEX_NAME    = 'canonical_display_domain_index'
        LEGACY_BACKUP_SUFFIX = ':before-backfill'
        LEGACY_MIGRATION     = 'migrations/2026-10-15/20261015_01_rename_ascii_display_domain_index.rb'

        # What an operator does about a key {.legacy_index_keys} finds.
        LEGACY_KEYS_ACTION = "Stop the application and run bin/ots migrate #{LEGACY_MIGRATION} --run".freeze

        # The keys still stored under the index's former name: the two the
        # rename migration reads. Read-only. An install that has them has not
        # run that migration, and the migration refuses to overwrite a key
        # under the current name, so {AsciiIndexBackfill} writes nothing
        # while one exists.
        #
        # @return [Array<String>] the keys that exist, the index before its backup
        # @raise when the datastore cannot be read
        def self.legacy_index_keys
          index   = Onetime::CustomDomain.ascii_display_domain_index
          old_key = index.dbkey.sub('ascii_display_domain_index', LEGACY_INDEX_NAME)
          raise "unexpected index key #{index.dbkey.inspect}" if old_key == index.dbkey

          [old_key, "#{old_key}#{LEGACY_BACKUP_SUFFIX}"].select { |key| index.dbclient.exists?(key) }
        end

        # @!attribute category [r] Symbol, one of CATEGORIES
        # @!attribute ascii_name [r] String, nil — the A-label; nil when :unconvertible
        # @!attribute holder_id [r] String, nil — identifier the index entry names
        # @!attribute verified_confirmed_at [r] Integer, nil — epoch seconds of
        #   the last passing TXT check (DNS proof); ownership_verified alone may
        #   be an operator override
        Row = Data.define(
          :category,
          :domain_id,
          :extid,
          :display_domain,
          :ascii_name,
          :holder_id,
          :org_id,
          :verification_state,
          :ownership_verified,
          :verified_by_override,
          :verified_confirmed_at,
          :created,
          :detail,
        )

        # An index field that no record row accounts for.
        Entry = Data.define(:category, :ascii_name, :holder_id, :detail)

        # A record that exists but could not be loaded.
        Unreadable = Data.define(:domain_id, :message)

        Result = Data.define(:rows, :entries, :errors) do
          def count(category)
            rows.count { |row| row.category == category } + entries.count { |entry| entry.category == category }
          end

          def counts
            CATEGORIES.to_h { |category| [category, count(category)] }
          end

          def rows_in(category)
            rows.select { |row| row.category == category }
          end

          def entries_in(category)
            entries.select { |entry| entry.category == category }
          end

          # @return [Hash{String => Array<Row>}] A-label => records sharing it
          def collision_groups
            rows_in(:collision).group_by(&:ascii_name)
          end

          # Whether anything needs an operator: collisions, conflicts, or
          # records that could not be loaded.
          def attention?
            ATTENTION_CATEGORIES.any? { |category| count(category).positive? } || errors.any?
          end

          # Whether the index already agrees with every record.
          def clean?
            counts.except(:ok, :unconvertible).values.all?(&:zero?) && errors.empty?
          end
        end

        # @return [Result]
        def call
          records, errors = load_records
          holders         = index.hgetall
          rows            = classify_records(records, holders)
          entries         = classify_unmatched_entries(holders, rows, records)

          Result.new(rows: rows, entries: entries, errors: errors)
        end

        private

        def model
          Onetime::CustomDomain
        end

        def index
          model.ascii_display_domain_index
        end

        def client
          model.dbclient
        end

        # @return [Array(Hash{String => CustomDomain}, Array<Unreadable>)]
        def load_records
          records = {}
          errors  = []

          scan_identifiers.each_slice(SCAN_BATCH) do |batch|
            load_batch(batch).each do |identifier, outcome|
              if outcome.is_a?(Unreadable)
                errors << outcome
              elsif outcome
                records[identifier] = outcome
              end
            end
          end

          [records, errors]
        end

        def scan_identifiers
          prefix = "#{model.prefix}:"
          suffix = ":#{model.suffix}"
          ids    = []

          client.scan_each(match: "#{prefix}*#{suffix}", count: SCAN_BATCH) do |key|
            identifier = key.delete_prefix(prefix).delete_suffix(suffix)
            # Records' identifiers carry no delimiter; anything else under the
            # pattern belongs to a different key shape.
            ids << identifier unless identifier.empty? || identifier.include?(':')
          end

          ids.uniq.sort
        end

        # load_multi raises for the whole batch when one hash cannot be
        # deserialised, so a failed batch is retried one record at a time.
        def load_batch(batch)
          batch.zip(model.load_multi(batch))
        rescue StandardError => ex
          OT.le "[Domains::AsciiIndexAudit] Batch load failed (#{ex.class}); loading one at a time"
          batch.map { |identifier| [identifier, load_one(identifier)] }
        end

        def load_one(identifier)
          model.find_by_identifier(identifier)
        rescue StandardError => ex
          Unreadable.new(domain_id: identifier, message: "#{ex.class}: #{ex.message}")
        end

        def ascii_name_for(display_domain)
          return nil if display_domain.to_s.empty?

          model.ascii_display_domain(display_domain)
        rescue Onetime::DomainValidation::AsciiHostname::ConversionError
          nil
        end

        def classify_records(records, holders)
          ascii_names = records.transform_values { |record| ascii_name_for(record.display_domain) }
          own_names   = records.filter_map do |identifier, record|
            reason = ascii_names[identifier] && model.own_name_conflict(record.display_domain)
            [identifier, reason] if reason
          end.to_h
          groups      = ascii_names.except(*own_names.keys).values.compact.tally

          rows = records.map do |identifier, record|
            ascii_name       = ascii_names[identifier]
            holder           = ascii_name && holders[ascii_name]
            category, detail = categorize(identifier, ascii_name, holder, groups, records, own_names[identifier])
            build_row(identifier, record, category, ascii_name, holder, detail)
          end

          rows.sort_by { |row| [row.ascii_name.to_s, row.display_domain.to_s, row.domain_id.to_s] }
        end

        def categorize(identifier, ascii_name, holder, groups, records, own_name)
          return [:unconvertible, 'name is blank or has no A-label form'] if ascii_name.nil?

          return [:conflict, own_name] if own_name

          shared = groups.fetch(ascii_name, 0)
          return [:collision, "#{shared} records share #{ascii_name}"] if shared > 1
          return [:missing, nil] if holder.nil?
          return [:ok, nil] if holder == identifier

          if records.key?(holder) || record_exists?(holder)
            [:conflict, "entry names #{holder}, #{describe_holder(records[holder])}"]
          else
            [:stale, "entry names #{holder}, which no longer exists"]
          end
        end

        def describe_holder(holder_record)
          return 'which exists but could not be loaded' unless holder_record

          "stored as #{holder_record.display_domain.to_s.inspect}"
        end

        # The identifier is the one from the record's key, not record.identifier:
        # a hash without an objid field would otherwise get a generated one (and
        # an extid derived from it).
        def build_row(identifier, record, category, ascii_name, holder, detail)
          Row.new(
            category: category,
            domain_id: identifier,
            extid: record.objid.to_s == identifier ? record.extid : nil,
            display_domain: record.display_domain,
            ascii_name: ascii_name,
            holder_id: holder,
            org_id: record.org_id.to_s.empty? ? nil : record.org_id,
            verification_state: record.verification_state,
            ownership_verified: record.ownership_verified ? true : false, # boolean_field native
            verified_by_override: record.verified_by_override ? true : false, # boolean_field native
            verified_confirmed_at: record.verified_confirmed_at,
            created: record.created,
            detail: detail,
          )
        end

        # Index fields keyed by a name that no record has.
        def classify_unmatched_entries(holders, rows, records)
          matched = rows.filter_map(&:ascii_name).to_set

          entries = holders.filter_map do |ascii_name, holder|
            next if matched.include?(ascii_name)

            if records.key?(holder) || record_exists?(holder)
              Entry.new(
                category: :conflict,
                ascii_name: ascii_name,
                holder_id: holder,
                detail: "no record is named #{ascii_name}; the entry names #{holder}, #{describe_holder(records[holder])}",
              )
            else
              Entry.new(
                category: :stale,
                ascii_name: ascii_name,
                holder_id: holder,
                detail: "no record is named #{ascii_name}; the entry names #{holder}, which no longer exists",
              )
            end
          end

          entries.sort_by(&:ascii_name)
        end

        def record_exists?(identifier)
          return false if identifier.to_s.empty?

          client.exists?(model.dbkey(identifier))
        end
      end
    end
  end
end

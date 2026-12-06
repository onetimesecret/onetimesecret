# lib/onetime/models/custom_domain/certificate_issuance.rb
#
# frozen_string_literal: true

module Onetime
  class CustomDomain < Familia::Horreum
    # What Caddy last reported about certificate issuance for this domain.
    #
    # Caddy emits `cert_failed` when an on-demand order or a renewal fails
    # and `cert_obtained` when one succeeds. The edge forwards both to the
    # internal ACME app (POST /api/internal/acme/events), which records them
    # here. Until then the only certificate signal was the scheduled TLS
    # probe, which says that a name has no certificate but not why, and
    # reaches each domain only every few hours.
    #
    # The record lives in its own hash (the `certificate_issuance` hashkey),
    # not in fields of the domain hash. A full #save writes every field of
    # the copy in hand, and verification and the scheduled refresh hold a
    # copy for seconds before saving; an event that lands in between would
    # be undone. Familia deletes the hash with the record (destroy!).
    #
    # Fields, all strings in the hash:
    #   failed_at    epoch seconds of the last failed attempt
    #   error        the error Caddy reported, as received (trimmed, see below)
    #   renewal      'true' when the failed attempt was a renewal
    #   failures     failed attempts since the last success
    #   obtained_at  epoch seconds of the last successful issuance
    #
    # A success removes the failure fields. A failure is also no longer
    # current once the TLS probe has seen a valid certificate after it
    # (#certificate_issuance_failure), so a lost `cert_obtained` event does
    # not leave a stale failure on the dashboard.
    module CertificateIssuance
      # Upper bound on the stored error text. ACME problem documents are
      # short; this only stops an odd error from growing the record.
      MAX_ERROR_LENGTH = 1_000

      FAILURE_FIELDS = %w[failed_at error renewal failures].freeze

      # Records a failed issuance or renewal attempt.
      #
      # @param error [String, nil] the error Caddy reported
      # @param renewal [Boolean] whether the attempt was a renewal
      # @param at [Integer] epoch seconds of the attempt
      # @return [void]
      def record_certificate_failure!(error:, renewal: false, at: Familia.now.to_i)
        key = certificate_issuance
        key.dbclient.multi do |tx|
          tx.hset(
            key.dbkey,
            'failed_at' => at.to_i.to_s,
            'error' => self.class.normalize_certificate_error(error),
            'renewal' => (renewal == true).to_s,
          )
          tx.hincrby(key.dbkey, 'failures', 1)
        end
        nil
      end

      # Records a successful issuance or renewal and clears any failure.
      #
      # @param at [Integer] epoch seconds of the issuance
      # @return [void]
      def record_certificate_obtained!(at: Familia.now.to_i)
        key = certificate_issuance
        key.dbclient.multi do |tx|
          tx.hset(key.dbkey, 'obtained_at', at.to_i.to_s)
          tx.hdel(key.dbkey, *FAILURE_FIELDS)
        end
        nil
      end

      # Forgets everything recorded, e.g. when an orphaned record is adopted
      # by a new organization.
      #
      # @return [void]
      def clear_certificate_issuance!
        certificate_issuance.delete!
        nil
      end

      # The current issuance failure, or nil when there is none.
      #
      # A failure is current while no success has been recorded at or after
      # it and the TLS probe has not seen a valid certificate since.
      #
      # @return [Hash, nil] { failed_at:, error:, renewal:, failures: }
      def certificate_issuance_failure
        # Raw read: the writers store plain strings with HSET, so Familia's
        # value deserialization (JSON) is not wanted here.
        key       = certificate_issuance
        data      = key.dbclient.hgetall(key.dbkey) || {}
        failed_at = data['failed_at'].to_i
        return nil unless failed_at.positive?
        return nil if data['obtained_at'].to_i >= failed_at
        return nil if certificate_seen_since?(failed_at)

        {
          failed_at: failed_at,
          error: data['error'].to_s,
          renewal: data['renewal'] == 'true',
          failures: [data['failures'].to_i, 1].max,
        }
      rescue StandardError => ex
        OT.le "[CustomDomain#certificate_issuance_failure] #{display_domain}: #{ex.message}"
        nil
      end

      private

      # Whether the stored probe result shows a valid certificate observed
      # after the given time. Reads the loaded vhost blob only.
      def certificate_seen_since?(time)
        blob = parse_vhost
        return false unless blob.is_a?(Hash)

        blob['has_ssl'] == true && blob['ssl_checked_unix'].to_i > time
      end

      module ClassMethods
        # Error text as stored: one line, printable, bounded.
        #
        # @param error [Object]
        # @return [String]
        def normalize_certificate_error(error)
          text = error.to_s.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
          text = text.gsub(/[[:cntrl:]]+/, ' ').squeeze(' ').strip
          text.length > MAX_ERROR_LENGTH ? "#{text[0, MAX_ERROR_LENGTH - 1]}…" : text
        end
      end

      def self.included(base)
        base.extend(ClassMethods)
      end
    end
  end
end

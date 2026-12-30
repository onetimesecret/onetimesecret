# lib/onetime/session/ended.rb
#
# frozen_string_literal: true

require 'openssl'
require 'familia'
require 'securerandom'

require_relative '../session'

module Onetime
  # Short-lived tombstone for an intentionally ended session ID. It prevents
  # an in-flight request from restoring the old blob after logout or renewal,
  # including sessions with no Rodauth active-session row.
  #
  # Mark before deleting the blob. Writers check after SET and delete their
  # copy if marked. If the writer misses the marker, the ender's DEL follows
  # the writer's SET. Checking only before SET would leave a race.
  #
  # Between that SET and that delete the copy exists for a moment, so readers
  # check too, after GET: a copy found under a marked ID signs nobody in
  # (RackStore#find_session).
  #
  # A renewal ends an ID too, but moves the data to a new one, so it must know
  # whether somebody else ended the session. Its marker has a nonce as value
  # and is written only where there is none. Every other end writes {ENDED}
  # over whatever is there. After its own SET the writer of the new ID reads
  # the old marker: with any other value the new copy is taken back out
  # (RackStore#write_session). So an end is seen both before the renewal and
  # between the renewal and the write.
  #
  # Use a full, domain-separated HMAC, never the bearer ID. Keep `session`
  # out of the prefix so the admin session scan does not list tombstones.
  # {TTL} must outlast potentially delayed writes, not the session itself.
  # Puma's worker timeout is not a request deadline.
  module Session::Ended
    extend self

    KEY_PREFIX = 'ended_sid'
    DOMAIN     = 'session-ended:v1'
    TTL        = 3600
    ENDED      = '1'

    # @param sid [String, #public_id, nil] the plain session id
    # @return [String, nil] the marker key, nil for a blank id
    def key_for(sid)
      plain = sid.respond_to?(:public_id) ? sid.public_id : sid
      plain = plain.to_s
      return nil if plain.empty?

      digest = OpenSSL::HMAC.hexdigest(OpenSSL::Digest.new('sha256'), OT.global_secret.to_s, "#{DOMAIN}:#{plain}")
      Familia.join(KEY_PREFIX, digest)
    end

    # Record that `sid` was ended. Call it BEFORE deleting the blob.
    #
    # Never raises: ending the session matters more than the marker, and a
    # caller that could not set it is exactly where it was before this
    # existed. The failure is logged with the handle, never the sid.
    #
    # With `renewal:` the marker gets that nonce, and only if there is no
    # marker, in one step. A marker with the same nonce counts as written: the
    # client can send a SET again when its reply was lost. Any other marker is
    # answered with `:already_ended`. That value is truthy: compare it.
    #
    # @param renewal [String, nil] the nonce of a renewal ({renewal_nonce})
    # @return [Boolean, Symbol] true when the marker was written, false when it
    #   could not be, :already_ended (only with `renewal:`) when somebody else
    #   ended the id
    def mark(sid, dbclient: nil, renewal: nil)
      key = key_for(sid)
      return false if key.nil?

      db = dbclient || Familia.dbclient
      if renewal
        return true if db.set(key, renewal, ex: TTL, nx: true)

        return db.get(key) == renewal ? true : :already_ended
      end

      db.set(key, ENDED, ex: TTL)
      true
    rescue StandardError => ex
      OT.lw "[session_ended] marker could not be written (session_handle=#{handle(sid)}): #{ex.class}: #{ex.message}"
      false
    end

    # One EXISTS. Raises on a datastore error: the callers are the session
    # write and the session read. The rescue of the write reports it as failed,
    # because a write that cannot be checked must not be reported as saved. The
    # rescue of the read answers an empty session under a new id.
    #
    # @return [Boolean]
    def ended?(sid, dbclient: nil)
      key = key_for(sid)
      return false if key.nil?

      reply = (dbclient || Familia.dbclient).exists(key)
      reply == true || (reply.is_a?(Integer) && reply.positive?)
    end

    # @return [String] a value for one renewal's marker
    def renewal_nonce
      SecureRandom.hex(16)
    end

    # Whether the marker of `sid` is still the one this renewal wrote. Raises
    # on a datastore error, like {ended?}: a renewal that cannot be checked
    # must not be reported as saved.
    #
    # @return [Boolean]
    def renewal_stands?(sid, nonce, dbclient: nil)
      key = key_for(sid)
      return false if key.nil? || nonce.to_s.empty?

      (dbclient || Familia.dbclient).get(key) == nonce
    end

    # End a session whose id was renewed or ended a moment ago, for a request
    # that came with the old cookie and was read as signed out. Writes only
    # over a marker that is there (XX): without one there is no renewal to stop,
    # and a made-up cookie leaves no key. Never raises, like {mark}.
    #
    # @return [void]
    def end_renewal(sid, dbclient: nil)
      key = key_for(sid)
      return if key.nil?

      (dbclient || Familia.dbclient).set(key, ENDED, ex: TTL, xx: true)
      nil
    rescue StandardError => ex
      OT.lw "[session_ended] renewal could not be stopped (session_handle=#{handle(sid)}): #{ex.class}: #{ex.message}"
      nil
    end

    # Log-safe identifier for a sid: the same keyed digest the colonel
    # session view shows. Public so callers that must LOG a refused blob
    # delete (see {Onetime::Operations::Sessions::Store.destroy_blob}) have
    # one canonical, sid-safe handle helper and don't reimplement it.
    #
    # @param sid [String, Rack::Session::SessionId, nil]
    # @return [String, nil]
    def handle_for(sid)
      plain = sid.respond_to?(:public_id) ? sid.public_id : sid
      Onetime::SessionMetadata.handle_for(plain)
    rescue StandardError
      nil
    end

    private

    def handle(sid)
      handle_for(sid)
    end
  end
end

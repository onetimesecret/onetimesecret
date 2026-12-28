# apps/web/auth/config/features/otp_last_use.rb
#
# frozen_string_literal: true

module Auth::Config::Features
  # Reads a time of last use that an earlier version stored in the host's zone.
  #
  # Rodauth writes account_otp_keys.last_use from Ruby's clock, and refuses
  # every code that is not newer. Until Auth::DatabaseConnection.open read a
  # UTC server as UTC, a host in another zone stored that time in its own
  # zone. Read as UTC it is hours off:
  #
  # - East of UTC it is ahead of the clock, so each valid code would be
  #   refused, and counted as a failure, until the clock got there.
  # - West of UTC it is hours old, so a code that was just used would be
  #   accepted again.
  #
  # Both are read in the host's zone instead. A row that the current version
  # wrote is not ahead of the clock. One from exactly the host's offset ago can
  # be taken for a code that was just used: codes are then refused for about a
  # minute.
  #
  # Included in the Rodauth auth class by Features::MFA.
  module OtpLastUse
    # Seconds ahead of the clock from which last_use is read in the host's
    # zone. More than the clocks of two hosts are apart. Codes are refused
    # while an old row is less than this ahead, so it is short.
    AHEAD = 120

    def otp_valid_code?(code)
      correct_otp_last_use
      super
    end

    private

    def correct_otp_last_use
      return unless db.database_type == :postgres && db.timezone == :utc

      stored = otp_last_use
      return unless stored

      now  = Time.now
      wall = stored.getutc
      real = Time.local(wall.year, wall.month, wall.day, wall.hour, wall.min, wall.sec + wall.subsec)
      # A code for the next time step puts last_use up to one interval ahead.
      return if real == stored || real > now + _otp_interval

      # Three intervals: the longest that a code works, with otp_drift.
      just_used = real > now - (3 * _otp_interval)
      return unless stored > now + AHEAD || just_used

      otp_key_ds.where(otp_keys_last_use_column => stored).update(otp_keys_last_use_column => real)
    end
  end
end

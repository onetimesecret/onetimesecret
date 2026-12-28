# apps/web/auth/config/features/otp_last_use.rb
#
# frozen_string_literal: true

module Auth::Config::Features
  # Corrects a time of last use that an earlier version stored ahead of the
  # clock.
  #
  # Rodauth writes account_otp_keys.last_use from Ruby's clock, and refuses
  # every code from before it. Until Auth::DatabaseConnection.open read a UTC
  # server as UTC, a host east of UTC stored that time in its own zone. Read
  # as UTC it is hours ahead, so each valid code would be refused, and counted
  # as a failure, until the clock got there.
  #
  # Included in the Rodauth auth class by Features::MFA.
  module OtpLastUse
    def otp_valid_code?(code)
      correct_otp_last_use
      super
    end

    private

    # Reads the stored wall clock in the host's zone, where it was written.
    # Only a time that is ahead of the clock now, and is not once it is read
    # that way, is changed. The corrected value is the real time of last use,
    # so a code that was used stays used.
    def correct_otp_last_use
      return unless db.database_type == :postgres && db.timezone == :utc

      stored = otp_last_use
      return unless stored && stored > Time.now + _otp_interval

      wall = stored.getutc
      real = Time.local(wall.year, wall.month, wall.day, wall.hour, wall.min, wall.sec + wall.subsec)
      return if real > Time.now

      otp_key_ds.where(otp_keys_last_use_column => stored).update(otp_keys_last_use_column => real)
    end
  end
end

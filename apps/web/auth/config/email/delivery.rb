# apps/web/auth/config/email/delivery.rb
#
# frozen_string_literal: true

require_relative '../../../../../lib/onetime/jobs/publisher'

module Auth::Config::Email
  module Delivery
    def self.configure(auth)
      # Configure email delivery using unified mailer
      auth.send_email do |email|
        Onetime.auth_logger.debug 'send_email hook called',
          {
            subject: email.subject.to_s,
            to: email.to.to_s,
            multipart: email.multipart?,
            rack_env: ENV.fetch('RACK_ENV', nil),
          }

        # Extract body content from multipart or simple email
        body_content = if email.multipart?
                         # For multipart, prefer text part for plain email delivery
                         # (Our mailer will send the plain text version)
                         email.text_part&.body&.decoded || email.body.to_s
                       else
                         email.body.to_s
                       end

        message = {
          to: email.to,
          from: email.from,
          subject: email.subject,
          body: body_content,
        }

        # A resend writes its new key only after this returns, so it has to
        # hear that a synchronous delivery failed (VerificationKey).
        fallback = @resending_verify_account_email ? :sync_raise : :sync

        # Rodauth calls this inside the transaction that writes the key. With
        # no job queue the email goes out right here, and a mail server can
        # take seconds to answer. A SQLite transaction holds the write lock of
        # the whole auth database from its start (Auth::DatabaseConnection), so
        # every sign-in would wait for that mail server; on PostgreSQL the
        # connection and its row locks are held. So the email waits for the
        # commit, and a request that is rolled back sends none. Outside a
        # transaction the block runs at once.
        db.after_commit(savepoint: true) do
          Onetime::Jobs::Publisher.enqueue_email_raw(message, fallback: fallback)
        end
      end
    end
  end
end

# apps/web/auth/config/email/delivery.rb
#
# frozen_string_literal: true

require_relative '../../../../../lib/onetime/jobs/publisher'

module Auth::Config::Email
  # Hands an auth email over only when the request has given its auth database
  # connection back.
  #
  # Rodauth sends most emails inside the transaction that writes their key. With
  # no job queue the request itself then talks to the mail server, which can
  # take seconds to answer:
  #
  # - A SQLite transaction keeps the write lock of the whole auth database from
  #   its start (Auth::DatabaseConnection), so one slow email stops every
  #   sign-in.
  # - Sequel runs an after_commit hook before the connection goes back to the
  #   pool, and the pool is small on SQLite and PostgreSQL alike. An email sent
  #   from the hook needs only a few slow requests at once to stop them.
  #
  # So the hook only puts the email in the outbox, and #transaction empties the
  # outbox once the outermost transaction is over. A transaction that is rolled
  # back sends nothing.
  module Delivery
    # Included in the Rodauth auth class by .configure, so `super` in
    # #transaction is Rodauth's own method.
    module Outbox
      # The outbox belongs to the outermost call. `ensure`, because a response
      # inside the block leaves it by `throw :halt`, which commits.
      def transaction(*, &)
        return super if @auth_email_outbox

        outbox = @auth_email_outbox = []
        begin
          super
        ensure
          @auth_email_outbox = nil
          outbox.each(&:call)
        end
      end

      private

      # Calls the block after the open transaction, or now if there is none.
      #
      # With no outbox at commit time the transaction was opened on `db`
      # directly, outside #transaction. No email is sent in one today; it would
      # go out from the hook.
      #
      # This is no Rodauth hook, so its name does not start with `after_`:
      # hook_ownership_spec.rb counts every such method as a wrapper of a hook.
      def once_transaction_is_over(&deliver)
        return db.after_commit(savepoint: true) { put_in_outbox(deliver) } if db.in_transaction?

        put_in_outbox(deliver)
      end

      # Whether the account still has the address it had when the email was
      # made. The emails sent here have a link that signs a person in or lets
      # them set a password, and an address change ends the links mailed before
      # it (Auth::Operations::RetireMailedKeys). A request that is under way at
      # that moment can write its key afterwards, so the link is not mailed.
      #
      # The caller asks after the key is committed. FOR UPDATE waits for an
      # address change that has not committed yet, which can have looked for
      # keys before this one was there. On SQLite such a change has the write
      # lock, so the key could not be written in between.
      #
      # An account that is gone has no address to compare, and its link does
      # not work.
      def mailed_address_current?(account_id, address)
        current = db[:accounts].where(id: account_id).for_update.get(:email)
        return true if current.nil? || OT::Utils.same_mailbox?(current, address)

        Auth::Logging.log_auth_event(:auth_email_withheld_address_changed, level: :info, account_id: account_id)
        false
      rescue Sequel::Error => ex
        # No email, and no error for the caller: only an account that exists
        # gets here.
        Auth::Logging.log_error(:auth_email_withheld_address_unknown, exception: ex, account_id: account_id)
        return false unless @resending_verify_account_email

        # A resend stores its new key unless it hears that nothing was mailed,
        # and answers as usual itself (VerificationKey).
        raise Onetime::Mail::DeliveryError.new('The address of the account could not be read', original_error: ex, transient: true)
      end

      def put_in_outbox(deliver)
        @auth_email_outbox ? @auth_email_outbox << deliver : deliver.call
      end
    end

    def self.configure(auth)
      auth.auth_class_eval { include Outbox }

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

        # The recipient as it was given, not `email.to`: that is what the mail
        # gem parsed and decoded, and it can name a different mailbox. The
        # mailer refuses a recipient that is not one mailbox.
        message = {
          to: Array(email[:to]&.unparsed_value),
          from: email.from,
          subject: email.subject,
          body: body_content,
        }

        # A resend writes its new key only after this returns, so it has to
        # hear that a synchronous delivery failed (VerificationKey).
        fallback = @resending_verify_account_email ? :sync_raise : :sync

        # Read now: the block runs when `account` can be another one.
        mailed_to = account && [account[:id], account[:email]]

        once_transaction_is_over do
          next if mailed_to && !mailed_address_current?(*mailed_to)

          Onetime::Jobs::Publisher.enqueue_email_raw(message, fallback: fallback)
        end
      end
    end
  end
end

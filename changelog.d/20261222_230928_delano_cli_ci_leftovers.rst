Changed
-------

- A list option given more than once adds up.
  ``bin/ots migrations rotate-pending-invitations --only A --only B``
  rotated B alone and did not mention A. This also covers
  ``bin/ots worker --queues``, ``--entitlements`` and
  ``--marketing-features`` of ``bin/ots billing products create``, and
  ``--entitlements`` of ``bin/ots billing products update``. A script that
  repeats one of these to override an earlier value now gets both. (!5227)

Fixed
-----

- A test email through the log-only mail transport is no longer reported
  as sent. The admin email tools, ``bin/ots email test``,
  ``bin/ots email send --execute`` and the test email of a custom sender
  domain say that the message was written to the log and not mailed.
  (!5227)

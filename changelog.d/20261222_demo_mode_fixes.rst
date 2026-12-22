Changed
-------

- Every process logs a warning at boot when demo mode is on, with the purge
  interval, billing off and the mail policy. Boot used to read ``DEMO_MODE``
  without a log line.
- The Colonel overview's demo panel warns when no purge has succeeded for
  more than two intervals, and shows whether billing is on. A purge that
  failed on every run showed only an old time. ``bin/ots demo status``
  reports the same condition as ``purge_overdue``.

Fixed
-----

- In demo mode the create form and the Incoming Secrets form no longer
  offer or show a lifetime longer than the purge interval. They showed the
  normal choices, 7 days on the Incoming Secrets form, while every share
  was stored with the interval.
- In demo mode, mail to a recipient outside ``MAIL_ALLOWED_DOMAINS`` is
  skipped: it is logged as blocked and the queue worker records it as
  ``skipped``. It was recorded as a permanent delivery failure and moved to
  the dead-letter queue.
- The demo purge sweep continues past a receipt it cannot read or remove. It
  logs that receipt, removes the rest and records the run as ``partial``.
  One such receipt used to end every sweep, leaving later receipts to expire
  on their own.
- Demo mode without ``MAIL_ALLOWED_DOMAINS`` no longer changes the provider
  that custom sender domains are set up with. A domain's sender configuration
  with no provider of its own resolved to ``disabled``, and verifying or
  provisioning it failed with an unknown provider error.

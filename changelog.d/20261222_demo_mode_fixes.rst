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

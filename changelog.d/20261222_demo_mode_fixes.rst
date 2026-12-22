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

Removed
-------

- The end-user feedback feature is gone. OneTimeSecret no longer ships the
  ``POST /api/v3/feedback`` endpoint, the ``/feedback`` page, the feedback
  form and modal (including the feedback control on custom domain pages),
  the stored feedback messages, the feedback rate limiter, the staff
  feedback email or the feedback lists on the colonel dashboard. The
  feature was not needed by the open source project, confused visitors on
  custom domains, and added security surface.
- The workspace footer "Feedback" link is gone.
- These settings were removed and no longer have any effect:
  ``FEEDBACK_TO_EMAIL`` (``emailer.feedback_to``), ``VALKEY_DBS_FEEDBACK`` and
  ``REDIS_DBS_FEEDBACK`` (``redis.dbs.feedback``), ``WORKSPACE_FEEDBACK_URL``
  and ``WORKSPACE_FEEDBACK_ENABLED``. A leftover value in an env file or
  ``config.yaml`` does not stop the app from starting. Boot logs a
  ``CONFIG DEPRECATION`` line naming it, even under the default strict
  ``DEPRECATED_CONFIG_MODE``. Remove the leftover value to clear the line.
- The ``feedback`` kind is gone from ``bin/ots ratelimit`` and the colonel
  rate-limit tools.
- A new migration deletes the stored feedback data: the
  ``feedback:instances`` sorted set (the submitted messages), the older
  ``onetime:feedback`` sorted set that releases before October 2025 used for
  the same messages, and any ``feedback:submissions:*`` /
  ``feedback:locked:*`` rate limit keys. It checks the message sets in the
  default database and in database 11, where older releases kept them.
  Preview the migration with
  ``bin/ots migrate 20261129_01_remove_feedback_data``, then apply it with
  ``bin/ots migrate --run 20261129_01_remove_feedback_data``. It is
  optional: nothing reads these keys anymore, and the rate limit keys
  expire on their own. To keep the messages, export them first:

  .. code-block:: sh

     valkey-cli ZRANGE feedback:instances 0 -1 WITHSCORES > feedback-export.txt
     valkey-cli ZRANGE onetime:feedback 0 -1 WITHSCORES > feedback-legacy-export.txt
     valkey-cli -n 11 ZRANGE onetime:feedback 0 -1 WITHSCORES > feedback-legacy-db11-export.txt

  To clean up by hand instead of running the migration (add ``-n <db>``
  when your default database is not 0):

  .. code-block:: sh

     valkey-cli DEL feedback:instances onetime:feedback
     valkey-cli -n 11 DEL feedback:instances onetime:feedback
     valkey-cli --scan --pattern 'feedback:submissions:*' | xargs -r valkey-cli DEL
     valkey-cli --scan --pattern 'feedback:locked:*' | xargs -r valkey-cli DEL

Changed
-------

- ``CONTACT_URL`` now defaults to empty, and the footer Contact link is
  hidden until it is set. Before, it defaulted to ``/feedback``.
  Self-hosted operators who want a Contact link can set ``CONTACT_URL`` to
  their own contact or support page. The hosted service points it at an
  external support page.
- A ``CONTACT_URL`` still set to ``/feedback`` (copied from an older
  ``.env.reference``; also ``/feedback/`` or either with a query string) is
  treated as unset, so the footer does not show a dead Contact link. Boot
  logs a ``CONFIG DEPRECATION`` line for it and keeps starting. Set
  ``CONTACT_URL`` to your own contact page, or remove it, to clear the line.
- The "contact support" link in the security and account emails (email
  change requested, email changed, member removed, organization deleted)
  no longer points to ``/support``, which has no route and showed Not
  Found. It now points to ``CONTACT_URL`` when that is set (a relative path
  is joined to the site URL), otherwise to a ``mailto:`` link for
  ``BRAND_SUPPORT_EMAIL``. When neither is set, the emails leave the link
  out.

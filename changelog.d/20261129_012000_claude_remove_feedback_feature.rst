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
  ``feedback:instances`` sorted set (the submitted messages) and any
  ``feedback:submissions:*`` / ``feedback:locked:*`` rate limit keys. To keep
  the messages, export them first with
  ``valkey-cli ZRANGE feedback:instances 0 -1 WITHSCORES``. Preview the
  migration with ``bin/ots migrate 20261129_01_remove_feedback_data``, then
  apply it with ``bin/ots migrate --run 20261129_01_remove_feedback_data``.
  It is optional: nothing reads these keys anymore, and the rate limit keys
  expire on their own.

Changed
-------

- ``CONTACT_URL`` now defaults to empty, and the footer Contact link is
  hidden until it is set. Before, it defaulted to ``/feedback``.
  Self-hosted operators who want a Contact link can set ``CONTACT_URL`` to
  their own contact or support page. The hosted service points it at an
  external support page.
- The "contact support" link in the email-change notification emails now
  points to ``/support``, the path the other account emails already use,
  instead of ``/feedback``.

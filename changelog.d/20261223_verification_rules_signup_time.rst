Security
--------

- In simple auth mode a sign-up no longer waits for the mail server, so the
  time it takes to answer no longer tells whether the address is registered.
  The verification email goes to the job queue, or to a background thread when
  jobs are off.

Changed
-------

- In simple auth mode a verification email that could not be sent is now logged
  by the job worker, or as ``Fallback email delivery failed`` (logger ``Jobs``)
  when jobs are off. The log line ``[signup] Verification email failed`` is
  written only when the email could not be handed over. Update log alerts that
  match on it. An install with ``JOBS_ENABLED=true`` needs its job worker
  running for these emails, as it does for the other ones.

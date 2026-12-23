Security
--------

- In simple auth mode a sign-up no longer waits for the mail server. Only a
  sign-up for a new address waited, so the time it took to answer told whether
  an address was registered. The verification email now goes to the job queue,
  or to a background thread when jobs are off. What is left is the time it
  takes to store a new account, a few milliseconds. (!5228)

Changed
-------

- In simple auth mode a verification email that could not be sent is now logged
  by the job worker, or as ``Fallback email delivery failed`` (logger ``Jobs``)
  when jobs are off. The log line ``[signup] Verification email failed`` is
  written only when the email could not be handed over. Update log alerts that
  match on it. An install with ``JOBS_ENABLED=true`` needs its job worker
  running for these emails, as it does for the other ones. (!5228)

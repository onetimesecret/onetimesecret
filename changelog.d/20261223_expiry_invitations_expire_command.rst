Added
-----

- ``bin/ots customers expire-unverified`` runs the expiry of unverified
  accounts once, for an install that has no ``bin/ots scheduler`` process. It
  lists what is due; ``--confirm`` removes it. From cron, export
  ``AUTHENTICATION_MODE`` in the crontab: without it the command refuses
  ``--confirm``. It exits 1 when an account could not be removed. (!5236)

Fixed
-----

- The colonel system settings response (``GET /api/colonel/config``)
  masks the credentials in its ``features`` section: the Approximated
  API key shows its last four characters only, and the incoming default
  passphrase is hidden whole. Feature flags, hosts, strategies and
  limits stay readable. A credential that the configuration reads as a
  number, a date or a symbol is masked too, in the ``emailer`` and
  ``mail`` sections also. (!5372)

- A plan preview applies only while the account of the session is a
  mailbox-verified colonel. After an account loses the colonel role,
  its next request gets the actual plan and the preview is removed
  from the session. (!5372)

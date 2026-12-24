Added
-----

- ``bin/ots customers unproven-passwords`` (full auth mode) lists the verified
  accounts whose password may be from a sign-up that was never proven: those
  that something other than the emailed link opened, such as SSO, an invitation,
  an operator or a sign-up that asked for no verification. It also counts the
  accounts with a password for which the audit log has nothing, for example a
  sign-up from simple auth mode that an operator verified. It is read-only, and
  its help says what the list cannot tell. (!5306)

Security
--------

- A sign-in at the same moment as the setup of the first second factor no
  longer keeps a session without that factor. Before, on PostgreSQL, such a
  sign-in could go on with the password or the mailed link alone, although the
  setup of the first authenticator app or passkey ends all other sessions. Now
  the sign-in is asked for the new factor, or the setup ends its session. This
  applies to full authentication mode with active sessions (on by default) and
  with MFA or passkeys on. SQLite was not affected. (!5573)

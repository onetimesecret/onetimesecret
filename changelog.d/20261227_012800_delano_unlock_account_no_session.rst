Security
--------

- Unlocking an account after too many failed sign-ins no longer signs the
  person in. The emailed unlock key lifts the lockout, and the person then
  signs in with their own method. Before, the key alone opened a session:
  without the passkey on an account that has no password, and on a custom
  domain restricted to a single sign-in method. Concerns installs with
  ``AUTHENTICATION_MODE=full``, where the lockout is on by default. (!5360)

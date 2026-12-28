Security
--------

- The admin page for a session no longer shows a value that is enough to act
  as the person the session belongs to. The raw data listed the value of every
  entry but the CSRF token. That included stored key names that contain the
  session id, the state of an SSO sign-in that is under way, and return paths
  that can contain a token.
  Only the values that support work needs are shown now, and every other one is
  replaced by ``[redacted]``. The name of each entry is still shown. The same
  applies to ``details.data`` in ``GET /api/colonel/sessions/:session_handle``.
  ``bin/ots session inspect`` still prints the values, with long ones
  shortened. (!5453)

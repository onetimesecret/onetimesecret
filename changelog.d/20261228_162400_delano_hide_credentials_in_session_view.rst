Security
--------

- The admin page for a session no longer shows a value that is enough to act
  as the person the session belongs to. The raw data listed the value of every
  entry but the CSRF token. That included stored key names that contain the
  session id while a plan preview is on, the token of an emailed link that was
  opened in that browser, and the state of an SSO sign-in that is under way.
  Only the values that support work needs are shown now, and every other one is
  replaced by ``[redacted]``. The name of each entry is still shown. The same
  applies to ``details.data`` in ``GET /api/colonel/sessions/:session_handle``.
  ``bin/ots session inspect`` still prints every value. (!5453)

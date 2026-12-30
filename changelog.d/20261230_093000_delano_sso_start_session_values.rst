Security
--------

- The request that starts an SSO sign-in no longer leaves its parameters or the
  address of the previous page in the session. Before, the session stored them
  whatever their length, so a visitor without an account could make a stored
  session very large. With Google, the ``state`` value that protects the sign-in
  is now always random; before, a ``state`` parameter in the request replaced
  it. Concerns installs with ``AUTHENTICATION_MODE=full`` and SSO. The sign-in
  works as before. (!5545)

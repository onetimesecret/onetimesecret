Security
--------

- A sign-in link sent by email now signs a person in directly only in the
  browser that requested it. In any other browser the page shows the address
  of the account and waits for the person to confirm. A link that was
  requested on a custom domain and opens on the main site asks for this
  confirmation too. Before, the link signed
  in every browser that opened it, so a person who followed someone else's
  link could be signed in to an account that is not theirs without notice.
  The sign-in request also needs the CSRF token now. Concerns installs with
  ``AUTH_EMAIL_AUTH_ENABLED=true``. (!5492)

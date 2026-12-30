Security
--------

- The plan selection that a sign-up in full authentication mode keeps until the
  first sign-in now has a limit on its size. A plan or billing interval of more
  than 1,024 bytes is ignored, and the query string of the request is not
  stored. (!5556)

Fixed
-----

- A sign-up no longer fails when the plan selection or the page to return to
  cannot be stored, or when the plan lookup fails. Before, the person got an
  error, and the address could not sign up again until the leftover record
  expired or an operator removed it. In simple authentication mode, a sign-up
  with an unreadable invitation token now completes, and a password that cannot
  be hashed no longer leaves a record. (!5556)

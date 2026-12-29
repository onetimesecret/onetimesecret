Security
--------

- Only members of the organization that owns a custom domain can sign in on
  that domain. Before this change, an account with a valid credential got a
  session on each custom domain that had sign-in on. Other accounts now get a
  403 answer with the reason ``not_a_domain_member`` after the credential check.
  No role is exempt. A sign-in through the domain's own SSO provider and an
  account with a pending invitation to the organization are let through.
  API keys are not affected. (!5525)

Changed
-------

- An account that signed up on a custom domain becomes a member of the
  organization that owns the domain, with access to that domain alone. The
  membership is created at the first sign-in on the domain. The account keeps
  its own workspace. Accounts that signed up on a custom domain before the
  sign-up domain was recorded (full authentication mode before !5490) are not
  joined. An administrator of the organization must invite them. (!5525)

Fixed
-----

- The new sign-in alert email names the custom domain when a member signs in
  on a custom domain. It named the main site before. (!5525)

Security
--------

- **Check who signs in on your custom domains before upgrading.** Only members
  of the organization that owns a custom domain can sign in on that domain.
  Before this change, an account with a valid credential got a session on each
  custom domain that had sign-in on. After the upgrade, an account that is not
  a member gets a 403 answer with the reason ``not_a_domain_member`` after the
  credential check, and the log has ``login_blocked_not_a_domain_member``. An
  SSO sign-in is sent back to the sign-in page with the same message. Simple
  authentication mode answers 401 and logs ``Login rejected: not a member of
  the domain organization``. The
  account can still sign in on the main site. To let it in, an administrator
  of the organization invites it. No role is exempt, so a colonel that is not a
  member is refused too. An account with a pending invitation to the
  organization is let through. So is a sign-in through the domain's own SSO
  provider, with the limit for linked identities that !5532 adds.
  Invitation sign-up on a custom domain answers 404 for an invitation from a
  different organization. API
  keys and open sessions are not affected. There is no setting to turn the
  check off. See ``docs/runbooks/cannot-log-in-or-create-account.md``. (!5525)

Changed
-------

- An account that signed up on a custom domain becomes a member of the
  organization that owns the domain, with access to that domain alone. The
  membership is created at the first sign-in on the domain, if sign-up is
  still on for the domain then. The account keeps its own workspace. Accounts
  that signed up on a custom domain before the sign-up domain was recorded
  (full authentication mode before !5490) are not joined. An administrator of
  the organization must invite them. (!5525)

Fixed
-----

- The new sign-in alert email names the custom domain when a member signs in
  on a custom domain. It named the main site before. (!5525)

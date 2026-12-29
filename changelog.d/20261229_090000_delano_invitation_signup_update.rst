Security
--------

- Signing up from an invitation now follows the sign-in setting of the site it
  is opened on. Before, a custom domain with sign-in off refused password
  sign-in but still created a password account and signed the person in when
  they signed up from an invitation there. Sign-in is off on a custom domain
  until its owner turns it on. The invitation stays valid, and the invitation
  page offers SSO if the domain has it, or says that sign-in is not available.
  With ``AUTH_SIGNIN=false``, the main site also refuses sign-up from an
  invitation, and the page offers the platform's SSO if it is set up and the
  site's method restriction permits it. The sign-up setting does not affect
  invitations. (!5491)

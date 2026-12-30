Security
--------

- Password-reset, sign-in and verification emails requested on a custom domain
  now link to that domain only for a member whose account was created there.
  Before, every member of the organization that owns the domain got a link on
  it. The key in such a link is good for the whole account, and whoever controls
  the domain can read it. Invited members, and an owner who signed up on the
  main site, now get an email with the link and the branding of the main site.
  A sign-in link then signs them in on the main site and not on the custom
  domain. To sign in on the custom domain they use a password, a passkey
  registered there or SSO. (!5534)

- When custom domains are off (``DOMAINS_ENABLED=false``), these emails always
  link to the main site. Before, a domain that was registered earlier could
  still be used. (!5534)

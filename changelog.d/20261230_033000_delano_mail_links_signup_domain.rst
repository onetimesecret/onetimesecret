Security
--------

- Password-reset, sign-in, verification and unlock emails requested on a custom
  domain now link to that domain only for a member whose account was created there.
  Before, every member of the organization that owns the domain got a link on
  it. The key in such a link is good for the whole account, and whoever controls
  the domain can read it. Invited members, and an owner who signed up on the
  main site, now get an email with the link and the branding of the main site.
  A sign-in link then signs them in on the main site and not on the custom
  domain. To sign in on the custom domain they use another method that the domain
  accepts. (!5534)

- **Check custom domains that accept only sign-in links before upgrading.** On
  such a domain, a member whose account was not created there can no longer sign
  in, and neither can an owner who signed up on the main site. Remove the
  restriction to sign-in links in the domain's sign-in settings, or choose a
  different method. If the restriction is for the whole install, change it there:
  a domain cannot override it. (!5534)

- A member whose only second factor is a passkey registered on the custom domain
  cannot complete a sign-in with an emailed link that opens on the main site.
  They sign in on the custom domain with the passkey, or with their password and
  the passkey. (!5534)

- When custom domains are off (``DOMAINS_ENABLED=false``), these emails always
  link to the main site. Before, a domain that was registered earlier could
  still be used. (!5534)

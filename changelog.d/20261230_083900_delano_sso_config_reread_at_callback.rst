Security
--------

- An SSO sign-in on a custom domain now ends when the SSO configuration of the
  domain changes while the identity provider answers. Before, a sign-in that had
  already reached the provider was still completed after an administrator had
  deleted or disabled SSO for the domain, or had changed its credentials, and
  the person became a member of the organization. The list of allowed email
  domains is also applied as it is at the end of the sign-in. Concerns installs
  with ``AUTHENTICATION_MODE=full`` where organizations configure their own
  provider. When only the credentials changed, a second sign-in works. (!5544)

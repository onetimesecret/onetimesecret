Fixed
-----

- A removed custom domain stays removed when a copy loaded before the
  removal is saved later. The save is refused instead of storing the record
  again under its old organization with its old verification, missing from
  the organization's domain list, with the name blocked for every
  organization.

- A domain verification that passes for a domain removed or moved to
  another organization while the check ran no longer creates a virtual host
  at the certificate provider for it, and no longer moves a transferred
  domain back to its previous organization.

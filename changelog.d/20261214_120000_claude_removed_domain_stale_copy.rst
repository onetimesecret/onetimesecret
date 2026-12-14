Fixed
-----

- Removing a custom domain while a brand update, favicon fetch or domain
  verification for it was still running could bring the domain back. A
  brand or image update stored the whole record again: under its old
  organization, with its old verification state, missing from the
  organization's domain list, and with its name blocked for every
  organization. A favicon fetch or verification could leave a partial
  record of the fields it wrote. The domain now stays removed, and a brand
  or image update still in progress for it answers 404.

- A domain verification that passes for a domain removed or moved to
  another organization while the check ran no longer moves a transferred
  domain back to its previous organization. It no longer creates a virtual
  host at the certificate provider for a domain removed before that step,
  and deletes the one it created for a domain removed during that step.
  A verification that runs between the removal's virtual host delete and
  the end of the removal can still leave a virtual host behind.

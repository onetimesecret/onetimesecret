Changed
-------

- Ruby integrations that partially update a stored ``CustomDomain`` inside
  a surrounding Familia transaction or pipeline now get
  ``Familia::OperationModeError``. Run the partial write separately, or
  group changes with setters in that domain's own ``atomic_write`` block.
  A second copy of the same record cannot join that block.

Fixed
-----

- Removing a custom domain while a brand update, image removal, favicon
  fetch or domain verification for it was still running could bring the
  domain back. A brand update or image removal stored the whole record
  again: under its old organization, with its old verification state,
  missing from the organization's domain list, and with its name blocked
  for every organization. A passing verification that had to create the
  virtual host did the same, with the domain marked verified. A favicon
  fetch, or a verification that did not need to create the virtual host,
  could leave a partial record of the fields it wrote, and a favicon fetch
  the icon it found. The domain now stays removed, and a brand update or
  image removal still in progress for it answers 404.

- Moving a custom domain to another organization while a brand update or
  image removal for it was still running could move the domain back: the
  previous organization got it again and the new owner lost it. The
  domain now stays with the organization it moved to, with its brand
  settings and images as they were, and the request answers 404.

- A domain verification that passes for a domain removed or moved to
  another organization while the check ran no longer moves a transferred
  domain back to its previous organization. It no longer creates a virtual
  host at the certificate provider for a domain removed before that step,
  and deletes the one it created for a domain removed during or right
  after that step, provided it still has the name lock and the name has
  not been registered again. Verification reports work in progress while
  removal is using the name.

- Inside a custom domain's own ``atomic_write`` block, updates and deletions
  made through ``multi_field_update`` or ``multi_field_fast_write`` could be
  undone by the final save even when the block reported success.

- ``bin/ots domains verify --dry-run`` no longer creates a virtual host at
  the certificate provider for a domain whose ownership is verified. A
  dry run now only reads from the provider, as its help describes.

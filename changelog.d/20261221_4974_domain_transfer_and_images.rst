Fixed
-----

- Failed custom domain transfers restore the original organization's domain
  listing along with the owner records. (#4974)
- Logo and icon uploads stop when the domain was removed or moved after the
  upload began, so an old request cannot write to its new owner. (#4974)

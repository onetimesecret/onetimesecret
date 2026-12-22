Changed
-------

- ``bin/ots domains backfill-ascii-index`` stops with exit status 1, in a
  dry run too, while the custom domain name index is still stored under its
  former key (``custom_domain:canonical_display_domain_index`` or its
  ``:before-backfill`` copy). It prints the keys it found and the rename
  migration to run. Before, an ``--apply`` created the new key, which the
  migration then refused to overwrite.
- ``bin/ots domains doctor --repair`` exits 2 while it reports
  ``ascii_index_legacy_key_present``, ``ascii_index_legacy_check_unavailable``
  or ``ascii_index_audit_unavailable``. It exited 0 when a repair of
  something else went through in the same run.

Fixed
-----

- Saving a custom domain's brand settings, or removing its logo or icon,
  writes the brand data and the record's timestamp in one step and no other
  field. Before, the request saved the whole record as it had loaded it, so
  a verification result stored in between was replaced, and the brand data
  was written with no check: a domain removed or moved to another
  organization during the request could be left with a brand key, or with
  the former organization's settings.
- A per-domain config write (API, homepage, incoming, sender, sign-in,
  sign-up, SSO) for a custom domain that was removed, or moved to another
  organization, after the request loaded it now answers 404 and writes
  nothing. This covers the create, update and delete requests of the
  domains API, the switch-on at the end of an SSO diagnostics run, and the
  domain config endpoints of the admin API. Before, a removed domain could
  be left with a config record, and a moved domain could have its config
  changed by a member of the organization it left.
- ``bin/ots domains transfer`` writes the new organization and the timestamp
  only. Before, it stored every field of the copy it had loaded, which undid
  a verification result stored while the transfer was waiting or running.
- Adding or repairing a custom domain whose record has no organization is
  refused with a try-again message while a removal, a transfer or a
  verification of the same name is in progress. Before, the record could be
  adopted between a removal's check and its delete, and was then removed
  after the operator was told the domain had been added.

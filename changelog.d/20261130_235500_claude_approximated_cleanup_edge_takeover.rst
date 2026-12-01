.. A new scriv changelog fragment.

Added
-----

- ``APPROXIMATED_VHOST_CLEANUP_TAKEN_OVER`` lets the
  ``remove_orphaned_approximated_vhosts`` chore clean up after this install's
  edge takes over Approximated addresses. Dry runs report provider status
  for takeover candidates. Takeover deletions require successful A and AAAA
  lookups and a recent provider check confirming ``apx_hit: false``. See the
  domain validation runbook for the cutover steps.

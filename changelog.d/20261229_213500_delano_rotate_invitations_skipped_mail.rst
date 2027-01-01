Fixed
-----

- ``bin/ots migrations rotate-pending-invitations --run`` stops before replacing
  links when delivery is disabled. It keeps the old link and reports a failure
  for addresses on the suppression list or blocked by the demo mail policy.
  A later delivery failure can still leave the old link invalid. (!5551)

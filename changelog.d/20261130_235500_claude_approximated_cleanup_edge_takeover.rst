.. A new scriv changelog fragment.

Added
-----

- ``APPROXIMATED_VHOST_CLEANUP_TAKEN_OVER`` lets the
  ``remove_orphaned_approximated_vhosts`` chore clean up after this
  install's edge takes over Approximated addresses. It lists the former
  ``proxy_host`` and/or addresses inside ``proxy_ip`` that now point at this
  edge. A domain that CNAMEs to a listed ``proxy_host``, or whose every
  address is listed, counts as moved, and Approximated's ``is_resolving``
  no longer blocks its delete. Unlisted ``proxy_ip`` addresses are still the
  cluster, and domains whose strategy is ``approximated`` are still skipped.
  The dry run log names the DNS evidence.

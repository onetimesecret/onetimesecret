.. A new scriv changelog fragment.

Added
-----

- ``features.domains.dns_target.host`` and ``.ip``
  (``DOMAINS_DNS_TARGET_HOST``, ``DOMAINS_DNS_TARGET_IP``) set where the
  domain setup pages tell customers to point a custom domain under every
  validation strategy except ``approximated``. Unset, the pages show the
  canonical domain as before, with ALIAS/ANAME for an apex domain. With an
  ``ip`` set (one IPv4 address; anything else is ignored and logged), an
  apex domain is given an A record. Use them when the
  canonical domain is behind a CDN, or after a move off ``approximated``
  where the install's own edge takes over the proxy addresses.

.. A new scriv changelog fragment.

Added
-----

- A custom domain can have its own validation strategy, overriding the
  install's ``features.domains.validation_strategy`` for that domain
  (ADR-015). ``bin/ots domains strategy DOMAIN... --set
  approximated|caddy_on_demand`` and ``--clear`` change it, as a dry run
  unless ``--apply`` is given, with a ``domain.validation_strategy.set``
  audit event. Use it to move an install off ``approximated`` a few domains
  at a time, or to keep chosen domains on ``approximated`` after the install
  strategy changes. ``passthrough`` cannot be set per domain, and a
  domain's own strategy is honored only while the install strategy is
  ``approximated`` or ``caddy_on_demand``.
- ``bin/ots domains doctor`` reports how many domains each strategy is in
  effect for, and lists each domain that has its own.
- The domain API record includes ``validation_strategy`` (the one in effect)
  and ``validation_strategy_overridden``.

Changed
-------

- Verification, the scheduled refresh, removal, serving and ownership
  decisions, the ``details.cluster`` API payload and the DNS widget token
  follow the strategy in effect for each domain. Installs with no per-domain
  strategy behave as before.
- The ``remove_orphaned_approximated_vhosts`` chore decides per domain: it
  skips a domain whose strategy is ``approximated`` and processes one that
  was moved off it, whatever the install strategy.
- Removing a domain that was moved off ``approximated`` also deletes the
  vhost it left there.
- The customer and Colonel pages show the first single address of
  ``approximated.proxy_ip`` as the A record target, so the setting can hold
  further addresses or CIDR ranges for the cleanup chore.

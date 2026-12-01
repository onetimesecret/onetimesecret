Added
-----

- The v3 API can issue short-lived PASETO bearer tokens when
  ``PASETO_ENABLED=true``. See ``docs/authentication/api-bearer-tokens.md``
  for setup and key rotation. (#2427, #4871, #4875)

- Organization owners with a Stripe customer can open the Customer Portal
  from the billing overview. Configure the portal in Stripe for live mode;
  set ``STRIPE_CHECKOUT_HOST`` when using a Stripe custom domain. (#4872)

- ``bin/logship`` sends logs to LogTide, Papertrail, Loki/Grafana Cloud or
  Datadog. See ``tools/logship/README.md``. (#4874)

- Browser error reports and the example Caddy configuration include request
  IDs for tracing failed requests. See
  ``docs/development/frontend-diagnostics.md``. (#4874)

Changed
-------

- **Check** ``SMTP_AUTH`` **before upgrading.** SMTP delivery now uses the
  configured mechanism (``plain``, ``login`` or ``cram_md5``). Choose one
  your server accepts; leaving it unset defaults to ``plain``. (#4889, #4890)

- Mail with invalid backend configuration stays queued for retry instead of
  going to the dead-letter queue. Monitor mail configuration error logs or
  queue depth; links in delayed messages may expire. (#4908)

- With ``approximated`` domain validation, virtual hosts are created after
  verification. Run ``bin/ots domains verify`` after adding the TXT record;
  ``domains create`` no longer accepts ``--cert`` or ``--no-cert``. (#4780,
  #4800)

- On v2 and v3 read routes, ``HEAD`` no longer consumes one-time secrets.
  On creation routes, ``OPTIONS`` no longer creates them. (#4866, #4871)

- JSON request bodies no longer override identifiers in the URL path. API
  clients should put the intended secret or receipt identifier in the path.
  (#4871, #4875)

- The v3 OpenAPI document now describes accepted reveal, burn and receipt
  parameters. (#4868, #4870)

Fixed
-----

- Secret creation no longer leaves a partial secret and receipt after a
  write fails. Reveal and burn update receipt state atomically. (#4866,
  #4867, #4869, #4873)

- Incoming secrets retain their metadata from the first save. (#4931)

- Malformed request input returns a client error instead of a server error.
  (#4866, #4871)

- Customer records recreated at sign-in record verification provenance from
  auth state. See ``docs/runbooks/sso-accounts-unverified.md`` for records
  that need operator review. (#4892)

Security
--------

- System roles now require mailbox proof. SSO-created and unverified accounts
  defer federated subscriptions until verification. Review
  ``docs/authentication/per-install-sso.md`` before upgrading and
  ``docs/operations/colonel-admin-guide.md`` for operator verification.
  (#4735, #4754, #4914)

- New tenant SSO accounts require a proven email domain. Operators using
  tenant SSO should plan domain proof before upgrading: use a Colonel
  override for ``passthrough`` installs or run ``bin/ots domains verify
  --all`` after upgrading on TXT-based installs. See
  ``docs/authentication/per-domain-sso.md``. (#4734, #4755)

- Updated Ruby dependencies with published security advisories, including
  Rack, Active Support, Active Model, Resolv, OmniAuth, SQLite, Nokogiri,
  Loofah and Sanitize. (#4883, #4910, #4915, #4941, #4886, #4895, #4874)

- Updated browser dependencies with published security advisories, including
  DOMPurify, Zod and Vue I18n. (#4853, #4854, #4887, #4884, #4885)

Documentation
-------------

- ``docs/runbooks/sso-accounts-unverified.md`` describes verification holds
  that customer diagnostics report but do not repair. (#4892)

AI Assistance
-------------

- Claude assisted with implementation and preparation of these notes, as
  recorded in the contributing commits.

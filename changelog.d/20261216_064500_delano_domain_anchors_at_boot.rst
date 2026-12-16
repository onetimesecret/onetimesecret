Changed
-------

- With the custom domains feature on, the app now refuses to start when
  ``DEFAULT_DOMAIN`` or ``HOST`` is not a usable host, such as the typo
  ``go.acme.cmo``, and the error names the setting. Before, it started and
  then refused sign-in and sign-up on every host. A usable host is a public
  domain, ``localhost``, an IP address, or a special-use name. See ADR-054.

Security
--------

- Updated ``jwt`` to 3.3.2 to reject tokens with a non-numeric ``nbf``
  (Not Before) value during validation.
  (`GHSA-gp6v-qjfx-hrxc <https://github.com/jwt/ruby-jwt/security/advisories/GHSA-gp6v-qjfx-hrxc>`__, !5179)

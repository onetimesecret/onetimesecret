Changed
-------

- ``bin/ots billing catalog validate`` warns when a local plan omits the
  ``custom_domains`` entitlement, including legacy plans. With ``--strict``,
  the warning makes validation fail. The check grants no entitlements.

Fixed
-----

- ``bin/ots organizations doctor --repair`` now repairs an organization
  whose owner is an anonymous customer when another member is recorded as
  an owner, by promoting that member. When no member can take over, the
  report names the ``organizations transfer-ownership`` command to run.
  Before, the report said a manual fix was required and named no next step.

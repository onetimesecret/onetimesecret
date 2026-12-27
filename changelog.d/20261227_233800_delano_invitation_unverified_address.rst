Security
--------

- SSO on a custom domain uses a pending invitation only when the address is
  not in doubt. When the identity provider reports the address as unverified
  and nobody has proven it since, the person joins the organization with the
  ``member`` role, as without an invitation, and the invitation stays
  pending. They used to get the role and the scope of the invitation. An
  organization owner can change the role in the member list. The access stays
  limited to that domain unless its SSO settings grant organization-wide
  access. (!5414)

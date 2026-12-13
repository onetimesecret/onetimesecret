.. A new scriv changelog fragment.

Security
--------

- The domain-context picker now respects a membership's domain scope. A
  member scoped to one custom domain of an organization saw every domain of
  that organization in the bootstrap ``custom_domains`` list (sent with each
  page and by ``GET /bootstrap/me``), and
  ``POST /api/account/update-domain-context`` accepted any of them as the
  session's domain context. Both now list or accept, per organization, only
  the domains the member's active membership can access: all of them for an
  org-scoped membership, the scoped domain for a domain-scoped one, and none
  without an active membership. The bootstrap ``domain_context`` value and
  the ``previous_domain_context`` field of the update response are checked
  with the same rule, so a domain context stored before this change for a
  domain outside the member's scope is no longer returned. Creating a secret
  with a sibling domain as ``share_domain``, and reading or managing a
  sibling domain through the domains API, were already refused and are
  unchanged.

- ``GET /api/domains/dns-widget/token`` now applies the membership's domain
  scope to the domain it names. A member scoped to one domain who names a
  sibling domain gets the answer for the install, as for an unknown name,
  rather than one based on the sibling's validation strategy.

- Adding a custom domain (``POST /api/domains/add``) is now refused for a
  member whose membership is scoped to one domain, with the same 403 response
  and error key the organization APIs use for actions that need an org-wide
  membership. A domain added that way would sit outside the member's own
  scope.

- A custom domain's SSO settings now respect the caller's domain scope. A
  member scoped to that domain who could manage its SSO saw the
  organization's other proven custom domains in the settings' list of
  verified email domains, and could set the identity provider, which decides
  sign-in for the whole organization: it creates accounts for any email
  domain the organization has proven, activates pending invitations for the
  addresses it asserts, and can make new members org-wide. The list now names
  only the domains the member can access. Creating, changing or deleting a
  domain's SSO settings now needs an organization-wide membership, as adding
  a domain does (same 403 response), and a diagnostics run no longer switches
  the settings on for a domain-scoped member (activation reports
  ``not_permitted``). Reading the settings, testing the connection and
  running diagnostics stay available, and site operators are not affected.
  Settings saved before the upgrade stay in effect; see the upgrade notes
  for how to review them.

- ``bin/ots memberships doctor --repair`` now removes a membership whose
  domain scope points to a deleted domain, and records the removal in the
  audit trail. It used to clear the scope, which made the member org-wide and
  gave them every domain of the organization. An organization's last owner is
  reported for manual repair instead. Run the doctor without ``--repair``
  first to review which members it would remove.

- The domain-context picker and ``update-domain-context`` no longer list or
  accept domains of archived organizations, which the organization list and
  the bulk mode of ``GET /api/account/permissions`` already leave out.

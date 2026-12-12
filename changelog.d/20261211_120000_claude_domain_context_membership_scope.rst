.. A new scriv changelog fragment.

Security
--------

- The domain-context picker now respects a membership's domain scope. A
  member scoped to one custom domain of an organization saw every domain of
  that organization in the bootstrap ``custom_domains`` list
  (``GET /bootstrap/me``), and ``POST /api/account/update-domain-context``
  accepted any of them as the session's domain context. Both now list or
  accept, per organization, only the domains the member's active membership
  can access: all of them for an org-scoped membership, the scoped domain
  for a domain-scoped one, and none without an active membership. The
  bootstrap ``domain_context`` value is checked with the same rule, so a
  domain context stored before this change for a domain outside the
  member's scope is no longer returned. Creating a secret with a sibling
  domain as ``share_domain``, and reading or managing a sibling domain
  through the domains API, were already refused and are unchanged.

- Adding a custom domain (``POST /api/domains/add``) is now refused for a
  member whose membership is scoped to one domain, with the same error the
  organization APIs use for actions that need an org-wide membership. A
  domain added that way would sit outside the member's own scope.

- The domain-context picker and ``update-domain-context`` no longer list or
  accept domains of archived organizations, which the organization list and
  the permissions API already leave out.

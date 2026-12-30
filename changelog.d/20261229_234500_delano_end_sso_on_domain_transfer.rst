Security
--------

- When an operator gives a custom domain to another organization, SSO of the
  organization that had it now ends with the transfer: the domain's SSO
  configuration is removed, sessions opened through SSO on the domain stop
  working, and its SAML identities no longer match. Before, the configuration
  and the identities stayed with the domain, so the former organization's
  identity provider could still sign people in to the new organization, and the
  new organization could set up SAML in a way that matched accounts of the
  former one. The adoption of a domain without an organization does the same.
  The receiving organization configures SSO again, also when both organizations
  belong to one customer. People who already have an account are added to that
  organization and then connect their SAML identity again. Domains transferred
  before this release are not changed. To end the former organization's SSO on
  such a domain, transfer it to another organization and back, then configure
  SSO again. This also ends the SAML identities of the organization that has
  the domain now, so its members connect theirs again. (!5526)

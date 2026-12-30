Security
--------

- The single sign-on and incoming secrets settings of a custom domain now have
  length limits. An organization administrator could save very long values, and
  the server loaded them for each visitor of that domain. A request to save
  or test SSO settings is refused when a value is too long: 100 characters for
  the display name, 255 bytes for the tenant ID, 1024 for the client ID, 4096
  for the client secret, 1280 for the OIDC issuer, 1024 for the SAML EntityID,
  2048 for the SAML sign-in and metadata URLs, 32 KB for the list of allowed
  email domains and 8 KB for the list of callback origins. The display name of
  an incoming secrets recipient is cut at 100 characters, also on the page when
  it was saved before. Saved SSO settings with a longer value keep working and
  can be switched off. Any other change to them, and switching them on again,
  needs a shorter value. (!5555)

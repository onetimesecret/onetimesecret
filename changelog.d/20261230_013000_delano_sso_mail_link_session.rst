Security
--------

- The emailed link that connects an SSO sign-in to an existing account without a
  password now works only in the browser that started the SSO sign-in. Before,
  it worked in any browser. The email goes to the account's owner whoever
  started the sign-in, so an owner who confirmed it could connect somebody
  else's SSO identity to the account. Concerns installs with
  ``AUTHENTICATION_MODE=full`` and install-wide SSO. A person who opens the
  email on a phone or in another browser is not signed in there, and the page
  tells them to go back to the first browser or to start the SSO sign-in again.
  The link stays valid for the first browser. A link that was sent before the
  upgrade and opened after it is refused in the same way. (!5529)

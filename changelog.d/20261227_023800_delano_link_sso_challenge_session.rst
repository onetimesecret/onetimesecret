Security
--------

- Linking an SSO sign-in to an existing account by entering the account's
  password now has to be finished in the browser that made the SSO sign-in.
  Before, the linking page worked in any browser that had its address, so a
  person who signed in with an identity that has somebody else's email
  address could pass the page on, and the account's owner would link that
  identity by entering their own password. Concerns installs with
  ``AUTHENTICATION_MODE=full`` and install-wide SSO. A linking page opened in
  another browser, or opened before the upgrade and submitted after it,
  reports the request as expired. Starting the SSO sign-in again in that
  browser works. (!5364)

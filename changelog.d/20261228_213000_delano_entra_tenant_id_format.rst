Security
--------

- The Microsoft Entra ID tenant ID of a custom domain has to be a UUID, the
  directory ID that the Entra admin center shows. Saving SSO settings accepted
  any text, although the connection test did not. A saved config with another
  value, such as ``common``, can no longer be used to sign in: visitors return
  to the sign-in page with a message, and the domain's owner has to save the
  directory ID instead. Sign-in then works for the accounts of that one
  directory. Install-wide Entra sign-in (``ENTRA_TENANT_ID``) has not
  changed. (!5467)

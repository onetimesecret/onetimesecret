Security
--------

- When the server fetches an SSO discovery document, SAML identity provider
  metadata or a custom domain's icon, the status line and headers of the
  response now have a size limit (64 KiB). Before, only the body had a limit, so
  a remote server could make the application use much memory with a header that
  did not end. The body limit now also applies to data after the end of a gzip
  stream and to the body of a redirect. These requests now ask for an
  uncompressed response. (!5511)

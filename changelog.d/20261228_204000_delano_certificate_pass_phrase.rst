Security
--------

- The server no longer waits for a pass phrase when it reads an encrypted
  certificate or key. OpenSSL asked for one on the terminal, and the server
  process stopped answering until somebody typed it. Such a value now gets the
  error of an unreadable one. This applies to SAML and passkeys, on installs
  where the application runs with a terminal or an open stdin, as in the Docker
  Compose files. A private key in the configuration has to be stored without a
  pass phrase: starting the server on a terminal and typing it no longer works.
  (!5464)
- A SAML IdP certificate longer than 16 KB is refused before it is read. An RSA
  certificate is 1 to 3 KB. (!5464)

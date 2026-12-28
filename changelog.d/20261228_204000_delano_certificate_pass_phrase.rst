Security
--------

- A certificate that is marked as encrypted is refused at once. OpenSSL asked
  for its pass phrase on the terminal of the server process, and the thread that
  read the certificate waited for an answer. This applies to SAML and passkey
  certificates, on installs where the application runs with a terminal or an
  open stdin. (!5464)
- A SAML IdP certificate longer than 16 KB is refused before it is read. An RSA
  certificate is 1 to 3 KB. (!5464)

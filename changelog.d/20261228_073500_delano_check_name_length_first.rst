Security
--------

- A domain name longer than the 253 characters that DNS allows is now refused
  before it is parsed. This covers the share domain of a new secret, a custom
  domain that is added, the signup and SSO allowlists of a custom domain, and
  the domain of an email address that is masked for a log line. Before, a very
  long name could keep a web process busy for seconds, also without a session.
  Concerns every install. (!5438)

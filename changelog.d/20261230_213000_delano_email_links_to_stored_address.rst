Security
--------

- A change of email address, and an invitation to an organization, now refuse an
  address that would be stored as a different one. This is the case for a few
  letters outside ASCII, such as ``ß``, which is stored as ``ss``, and the Greek
  ``ς``, which is stored as ``σ``. Before, the link was mailed to the address as
  it was typed, and the account got the other address. A confirmation link for
  such an address that is still open no longer works. An invitation that was
  sent before the upgrade still works until it expires: revoke it if it went to
  such an address. ``bin/ots customers change-email`` refuses these addresses
  too. (!5576)

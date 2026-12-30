Security
--------

- A change of email address, and an invitation to an organization, now refuse an
  address that would be stored as a different one. This is the case for a few
  letters outside ASCII, such as ``ß``, which is stored as ``ss``. Before, the
  link was mailed to the address as it was typed, and the account got the other
  address as a confirmed one. A confirmation link for such an address that is
  still open no longer works. ``bin/ots customers change-email`` refuses these
  addresses too. (!5576)

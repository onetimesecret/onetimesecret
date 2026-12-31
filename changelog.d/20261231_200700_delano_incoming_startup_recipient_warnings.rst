Fixed
-----

- The main site's Incoming form no longer offers a recipient whose address
  cannot receive a secret, such as ``ops@localhost``. Startup now uses the
  same address check as secret creation and logs a warning with the position
  of the entry. (!5605)

- Startup logs a warning for each Incoming recipient entry that has no email
  address or has an unsupported format. Before, it skipped most of these
  entries with no message. An ``INCOMING_RECIPIENT_N`` variable that is not
  set still logs nothing. (!5605)

- The Incoming address check no longer writes a refused recipient address to
  the log through the Truemail logger, and no longer does a DNS or SMTP check
  for domains in ``validation_type_for``. (!5605)

- An Incoming recipient with a blank display name shows the part of its address
  before the ``@``, and a display name that is a number no longer turns the
  form off. (!5605)

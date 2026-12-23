Added
-----

- With the receipt page turned off (``UI_CAPABILITIES_RECEIPT=false``), a
  person who generates a password now sees it one time below the form, with a
  copy button. The secret link is beside it, unless it was emailed. Before,
  they got the link but not the password. The rules of the receipt page apply
  here too: the password is shown only within ``GENERATED_VALUE_DISPLAY_TTL``
  seconds (``0`` turns this off), and not when it has a passphrase. (!5250)

Fixed
-----

- Copying the organization ID on the organization settings page no longer
  saves the form around it as well. (!5250)

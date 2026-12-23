Added
-----

- With the receipt page turned off (``UI_CAPABILITIES_RECEIPT=false``), a
  person who generates a password now sees it one time below the form, with
  its secret link and a copy button for each. Before, they got the link but
  not the password. The rules of the receipt page apply here too: the
  password is shown only within ``GENERATED_VALUE_DISPLAY_TTL`` seconds
  (``0`` turns this off), and not when it has a passphrase. (!5250)

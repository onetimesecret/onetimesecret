Fixed
-----

- With the receipt page turned off (``UI_CAPABILITIES_RECEIPT=false``), a
  person who creates a secret or generates a password stays on the page, and
  the list of recent secrets below the form has the link to share. The
  branded homepage of a custom domain shows that list too in this case.
  Before, the form went to a "not found" page and the link was not shown.
  The lists of secrets and the confirmation page of the incoming form no
  longer link to the receipt and burn pages while they are turned off. (!5234)

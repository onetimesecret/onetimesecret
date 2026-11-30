Fixed
-----

- Legacy ``/feedback`` links return 404 on noncanonical hosts when custom
  domains are disabled and when the configured contact URL has no hostname.
  Follow-up to !5029.

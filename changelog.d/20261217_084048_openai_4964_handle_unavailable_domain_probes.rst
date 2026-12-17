Fixed
-----

- Custom domain verification reports SSL as active only when the status check
  confirms it. The page clears old DNS warnings after TXT ownership is confirmed
  and retries adding newly verified domains to the link picker after a temporary
  permissions lookup failure. (!5162)

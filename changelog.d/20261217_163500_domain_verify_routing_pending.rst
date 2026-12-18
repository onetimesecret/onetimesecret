Fixed
-----

- Verifying a custom domain whose TXT record matches, but which does not point
  to us yet, now says that ownership is verified and asks the customer to check
  the address record from step 2. It used to show a green "Domain ownership
  verified." next to a "DNS incorrect" badge. A domain that points to us and is
  waiting for its first SSL certificate gets its own message. Green is used only
  once the domain is live; the earlier steps are shown in blue. (!5161)

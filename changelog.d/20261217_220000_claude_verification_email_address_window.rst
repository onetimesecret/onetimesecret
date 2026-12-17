Fixed
-----

- An email address now gets at most one account verification email per hour,
  whichever path sends it (sign-up, duplicate sign-up, resend, unverified
  sign-in, password reset for a pending account) and however many accounts
  were opened for it. Before, each account had its own five-minute resend
  limit, so an address someone else typed in could keep receiving the email.
  Requests answer the same whether or not an email went out.

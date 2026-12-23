Security
--------

- When a person verifies an account with the emailed link, an API key the
  account already had stops working, together with the bearer tokens made with
  it. It was made before anybody showed that the address is theirs: an operator
  can make a key for an unverified customer, and releases before v0.20 let a
  customer sign in and make one before following the link. This applies in
  both auth modes, and after an upgrade to every unverified account that is
  verified by its link. The person makes a new key in the account settings. An
  operator who gives an unverified customer a key can verify the customer
  first (``bin/ots customers verify``); a verification by an operator keeps
  the key. (!5228)
